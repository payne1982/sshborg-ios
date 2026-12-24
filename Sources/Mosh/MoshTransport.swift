// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// What the transport hands up: the screen, and the two facts the layer above
/// uses to keep one.
///
/// Class-bound and held weakly, because the session owns the transport and the
/// transport talks back to the session — a strong reference each way would keep
/// a closed session alive with its socket.
protocol MoshTransportListener: AnyObject {

    /// Terminal output to apply. The emulator may answer it — device status and
    /// identification replies — and that answer belongs in ``MoshTransport/type(_:)``,
    /// not in a discarded buffer.
    func onHostBytes(_ bytes: Data)

    func onHostResize(width: Int, height: Int)

    /// Predictive echo only; there is no prediction engine, so this is for the
    /// record.
    func onEchoAck(_ number: UInt64)

    /// The screen now *is* the state numbered `number`. A copy taken here is
    /// what makes ``onReturnToState(_:)`` possible later.
    func onStateReached(_ number: UInt64)

    /// Asks for the screen to be put back as it was at state `number`, because
    /// a frame has arrived that was computed against it and we have moved on.
    ///
    /// Returns `true` if it will be — the frame is then applied on top and
    /// supersedes what we had, being the newer state. `false`, the default, and
    /// the frame is dropped unacknowledged.
    func onReturnToState(_ number: UInt64) -> Bool
}

extension MoshTransportListener {
    func onHostResize(width: Int, height: Int) {}
    func onEchoAck(_ number: UInt64) {}
    func onStateReached(_ number: UInt64) {}
    func onReturnToState(_ number: UInt64) -> Bool { false }
}

/// The transport state machine: what to send, when to send it, and what to do
/// with what arrives.
///
/// **It owns no socket and starts no thread.** Every entry point takes the
/// current time and ``tick(now:)`` hands back the datagrams to put on the wire,
/// so the whole of the protocol's timing can be driven by a test with a clock it
/// controls — the only honest way to check retransmission and heartbeats, and
/// the reason there is no sleep and no call to a clock anywhere in this file.
/// The socket, the port hopping and the lifecycle belong to the layer above.
///
/// ### What the client has to keep
///
/// Upward, a list of states we have sent — a state being a count of user
/// actions, see ``MoshUserStream`` — and the newest one we believe the server
/// holds. Downward, **one** state only: the live terminal. Mosh's own client
/// keeps a queue of terminal snapshots so that it can apply a diff computed
/// against an older one; we do not, because our terminal is SwiftTerm and
/// copying it per frame is not a trade to make by default. An instruction whose
/// `oldNumber` is not the state we hold is therefore dropped, unacknowledged,
/// and the server — which diffs from what we last acknowledged — sends one we
/// can use. The cost is an occasional extra retransmission; the gain is that
/// the screen has exactly one copy.
///
/// Android measured what that costs on a real network and then softened it with
/// a history of screens; ``MoshTransportListener/onReturnToState(_:)`` is where
/// that would plug in here, and it is deliberately optional.
final class MoshTransport {

    /// What an arriving datagram turned out to be, for the layer that owns the
    /// socket: it is the difference between hearing from the server and merely
    /// hearing *something*.
    ///
    /// Liveness, first contact and the roaming all hang on that difference, and
    /// the address a datagram arrived from is not it. Android's `ab4a36c` found
    /// out the hard way: one junk datagram from the server's address committed a
    /// session to mosh instead of letting it fall back to SSH, and a trickle of
    /// the same kept a dead session from ever timing out.
    enum Arrival {
        /// Did not open under our key. Anyone can send one, and it says nothing
        /// about anything.
        case stray
        /// Opened, but its sequence number is not ahead of what we have seen: a
        /// copy of the past.
        case duplicate
        /// Opened under our key and never seen before. The only kind that proves
        /// the far end is there.
        case fresh
    }

    private let crypto: MoshCrypto
    private weak var listener: MoshTransportListener?
    private var mtu: Int

    private let sequence = MoshSequence()
    private let replay = MoshReplayFilter(weAreClient: true)
    private let assembly = MoshFragmentAssembly()
    private let fragmenter = MoshFragmenter()
    private let user = MoshUserStream()

    /// Exposed because the round-trip estimate is the most useful thing a
    /// diagnostic can show.
    let timing = MoshTiming()

    init(crypto: MoshCrypto, listener: MoshTransportListener?, mtu: Int = MoshTransport.defaultMTU) {
        self.crypto = crypto
        self.listener = listener
        self.mtu = mtu
    }

    // MARK: - Counters, which are the whole diagnostic

    /// The largest number of fragments one arriving instruction has been split
    /// into.
    var largestAssembly: Int { assembly.largestAssembly }

    /// See ``MoshFragmentAssembly/conflictingFragments``; anything but zero is a
    /// broken assumption.
    var conflictingFragments: Int { assembly.conflictingFragments }

    /// Frames thrown away because they were diffed against a state we no longer
    /// hold.
    ///
    /// The price of keeping one terminal instead of mosh's queue of them, and
    /// the number to look at when typing feels slow: each one costs a round trip
    /// plus ``ackDelay`` before the server sends a frame we can use.
    private(set) var staleFrames = 0

    /// Frames that would have been thrown away and were not, because the screen
    /// could be put back to what they were computed against.
    private(set) var returnedToState = 0

    /// Datagrams from the far end that opened and parsed.
    private(set) var receivedDatagrams = 0

    /// Datagrams the far end sent that never reached us, counted from the gaps
    /// it leaves in its own sequence numbers.
    ///
    /// The one number that tells a lossy link from a protocol getting in its own
    /// way, and the two have the same symptom. Reordering counts here too — a
    /// datagram that arrives late is already past what the replay filter
    /// expects — which is the right way round for a diagnostic, because to the
    /// protocol a late datagram and a lost one are the same thing.
    private(set) var missedDatagrams = 0

    /// Datagrams that did not authenticate: too short, or a failed tag. Anyone
    /// can send one to an open UDP port, so this is not a fault of the
    /// session's and is counted apart from what arrived *under our key*.
    private(set) var strayDatagrams = 0

    /// Datagrams that **did** authenticate and were still unusable: our own
    /// direction bit played back, fragments that contradict each other, an
    /// instruction we cannot parse.
    ///
    /// The line between the two counters is where Android landed after reading
    /// this file's first version, and it is a step further in than the note
    /// that prompted it: a datagram that got past the tag came from whoever
    /// holds the session key, so it is a version disagreement or a bug of ours
    /// and the reason is the whole value. On a working session this is the one
    /// that should be zero.
    private(set) var protocolErrors = 0

    /// The state numbers of the last frame we had to throw away: what it was
    /// diffed against, what it would have produced, and what we hold.
    ///
    /// Three shapes tell three different stories: `old` one behind `held` is the
    /// far end being optimistic and a round trip stale; `old` far behind is it
    /// having given up on our acknowledgements and fallen back to its oldest
    /// unacknowledged state; `new` equal to a number we have already seen is a
    /// retransmission we are counting twice.
    private(set) var lastStaleFrame = ""

    // MARK: - State

    private struct SentState {
        var timestamp: MoshTime
        let number: UInt64
        let actionCount: UInt64
    }

    private var sent: [SentState] = [SentState(timestamp: 0, number: 0, actionCount: 0)]
    private var assumedReceiver = 0

    private var ackNumber: UInt64 = 0
    private var heldState: UInt64 = 0

    /// The newest state ever applied to the screen, which is not always the one
    /// we hold: a frame diffed against an older state puts the screen back
    /// before drawing on top, and ``heldState`` goes back with it. This one only
    /// ever goes up, and it is what decides whether an arriving frame has
    /// anything to tell us.
    private var highestState: UInt64 = 0
    private var pendingDataAck = false

    private var lastHeard: MoshTime = 0

    /// When the person last did something, which is a reason to probe again at
    /// full rate even though nothing has answered. Taken from the user stream's
    /// count changing, since the loop ticks after every event, or from
    /// ``personIsBack(now:)``. See ``ackInterval(now:)``.
    private var lastUserAction: MoshTime = 0
    private var knownUserCount: UInt64?

    private var lastRoundTrip: MoshTime = 0
    private var nextAckTime: MoshTime = 0
    private var nextSendTime: MoshTime = MoshTransport.never
    private var mindelayClock: MoshTime = MoshTransport.never

    private var shutdownStart: MoshTime = MoshTransport.never
    private var shutdownTries = 0

    private(set) var shutdownInProgress = false

    /// True once the server has acknowledged our shutdown, or said it is going
    /// away itself.
    private(set) var shutdownAcknowledged = false

    private(set) var counterpartyShutdown = false

    private var highestSequence: UInt64?

    // MARK: - What the user does

    func type(_ bytes: Data) { user.type(bytes) }

    func resize(width: Int, height: Int) { user.resize(width: width, height: height) }

    /// The app is back on screen: the heartbeat returns to its full rate, and
    /// the next one goes now.
    ///
    /// Android leaves this for later, because a keystroke resets the back-off
    /// there too. Here it is the case that matters most: iOS suspends the app
    /// when it leaves the screen, so coming back after a long time away is how a
    /// mosh session is usually resumed, and the back-off has always reached its
    /// minute by then. Without this, a first probe lost to a radio still waking
    /// up would cost a minute of a screen that does not answer.
    func personIsBack(now: MoshTime) {
        lastUserAction = now
        nextAckTime = min(nextAckTime, now)
    }

    /// Begins the closing handshake: from here on every packet claims the
    /// shutdown state number, and the session is over when the server
    /// acknowledges it or ``shutdownTimedOut(now:)`` gives up on it.
    func startShutdown(now: MoshTime) {
        guard !shutdownInProgress else { return }
        shutdownInProgress = true
        shutdownStart = now
    }

    func shutdownTimedOut(now: MoshTime) -> Bool {
        shutdownInProgress
            && (shutdownTries >= Self.shutdownRetries || now - shutdownStart >= Self.activeRetryTimeout)
    }

    // MARK: - The clock

    /// When ``tick(now:)`` next has something to do, so an I/O loop can wait
    /// rather than spin.
    ///
    /// The contract, which mosh's own main loop follows too: **tick after every
    /// event** — a keystroke, a resize, an arriving datagram — and again when
    /// this time comes. A tick is what schedules work as well as what performs
    /// it, so the tick that first notices a keystroke computes when it may go
    /// out (never sooner than ``sendMinDelay``, so that a burst of keys becomes
    /// one packet) and the tick at that moment is the one that sends it.
    var nextWakeup: MoshTime { min(nextAckTime, nextSendTime) }

    /// The datagrams to send now, if any.
    ///
    /// Three things can make a packet: a diff we have not sent, an
    /// acknowledgement we owe within ``ackDelay`` of hearing something, and the
    /// ``ackInterval`` heartbeat that says we are still here. That heartbeat is
    /// what the battery note in the plan is about: three seconds is mosh's
    /// figure, not ours.
    func tick(now: MoshTime) throws -> [Data] {
        try calculateTimers(now: now)
        guard now >= nextAckTime || now >= nextSendTime else { return [] }

        let diff = try user.diff(from: sent[assumedReceiver].actionCount)
        if diff.isEmpty {
            if now >= nextAckTime { return try sendEmptyAck(now: now) }
            if now >= nextSendTime {
                nextSendTime = Self.never
                mindelayClock = Self.never
            }
            return []
        }
        guard now >= nextSendTime || now >= nextAckTime else { return [] }
        return try sendDiff(diff, now: now)
    }

    /// Drops to ``fallbackMTU`` after the kernel has refused a datagram as too
    /// big.
    ///
    /// The budget is a guess about the path, and the one thing that proves it
    /// wrong is `EMSGSIZE`. There is no way back up: mosh does not probe for a
    /// larger one either, and a session that works slightly less efficiently is
    /// the right end of that trade.
    func useFallbackMTU() { mtu = Self.fallbackMTU }

    /// Tells the transport which address family the socket got, because the two
    /// have different headers to pay for.
    func useMTU(forIPv4: Bool) { mtu = forIPv4 ? Self.ipv4MTU : Self.ipv6MTU }

    /// True when nothing has made it there and back for ``portHopInterval``: the
    /// cure is a new local port, because the usual reason is a NAT binding that
    /// has gone stale. Only the client does this — the server adopts whatever
    /// address it hears from, which *is* the roaming.
    func shouldHopLocalPort(now: MoshTime, lastHopAt: MoshTime) -> Bool {
        now - lastRoundTrip > Self.portHopInterval && now - lastHopAt > Self.portHopInterval
    }

    // MARK: - What arrives

    /// A datagram that did not authenticate is dropped here and tallied in
    /// ``strayDatagrams``: anyone can send one, and it says nothing about the
    /// session.
    ///
    /// Returns what it was, so the caller can tell the one kind that proves
    /// there is a far end from the two kinds anybody could have sent.
    ///
    /// Throws when the datagram *did* authenticate and is still not usable —
    /// our own traffic played back, or an instruction we cannot parse. That came
    /// from the real peer, so the reason is worth having. Either way the caller
    /// carries on: it is not a reason to end the session.
    @discardableResult
    func onDatagram(_ datagram: Data, now: MoshTime) throws -> Arrival {
        guard let opened = crypto.open(datagram) else {
            strayDatagrams += 1
            return .stray
        }
        // Everything from here on got past the tag, so a throw is counted as
        // ours rather than as the weather.
        do {
            return try receive(opened, now: now)
        } catch {
            protocolErrors += 1
            throw error
        }
    }

    private func receive(_ opened: MoshCrypto.Opened, now: MoshTime) throws -> Arrival {
        receivedDatagrams += 1

        let number = opened.nonce.sequence
        if let highest = highestSequence, number > highest + 1 {
            missedDatagrams += Int(number - highest - 1)
        }
        if highestSequence == nil || number > highestSequence! { highestSequence = number }

        let fresh = try replay.accept(opened.nonce)
        let packet = try MoshPacket.decode(opened.plaintext)

        if fresh {
            timing.onPacketReceived(
                timestamp: packet.timestamp, reply: packet.timestampReply, now: now
            )
            lastHeard = now
        }

        // A packet with no payload is a heartbeat with nothing in it. Mosh sends
        // them, and the timing above is the whole of what they are for; there is
        // no fragment to decode and asking for one would throw.
        guard !packet.payload.isEmpty else { return arrival(fresh: fresh) }

        guard let payload = try assembly.add(try MoshFragment.decode(packet.payload)) else {
            return arrival(fresh: fresh)
        }
        let instruction = try MoshInstruction.decode(fragmentPayload: payload)

        processAcknowledgement(instruction.ackNumber, now: now)

        if instruction.newNumber == Self.shutdownNumber {
            // The far end is going away. Acknowledge it so it can stop retrying,
            // and stop pretending we hold its states.
            //
            // **But its goodbye carries its last screen.** The closing number
            // replaces the next state number on a frame like any other, diff
            // included, so whatever the far end's terminal did in its final
            // moments — the shell's last words before it exited — arrives here
            // and nowhere else. Dropping it lost exactly that: an `ssh` typed
            // into a bastion that was refused at once, `; exit` behind it, and
            // the screen still showed the prompt from before the line was typed,
            // neither the line nor ssh's reason. Found on 24/12/2026 by
            // `MoshRoadTests`, against a real mosh-server.
            //
            // Applied once — the retries that follow carry the same diff, and
            // `highestState` stops them — and only against a state we hold or
            // can return to, the same rule as any frame. Otherwise the screen
            // is left as it was, which is no worse than before.
            counterpartyShutdown = true
            if highestState != Self.shutdownNumber {
                if !instruction.diff.isEmpty, holdsOrReturns(to: instruction.oldNumber) {
                    try applyHostDiff(instruction.diff)
                }
                heldState = Self.shutdownNumber
                highestState = Self.shutdownNumber
            }
            ackNumber = Self.shutdownNumber
            pendingDataAck = true
            return arrival(fresh: fresh)
        }

        // Nothing newer than what the screen has already been: a retransmission,
        // a duplicate, or a datagram that overtook its neighbour on the way
        // here. The replay filter hands all of those on deliberately, because
        // being idempotent about them is *this* layer's job — and until
        // Android's `ab4a36c` it was not. It dropped only `newNumber ==
        // heldState`, so a frame diffed against a state the screen could still
        // be put back to was applied on top of it: two frames arriving the wrong
        // way round took the screen **backwards**, which is ordinary UDP and
        // needs nobody's help, and anyone able to copy one datagram back onto
        // the wire could do it on purpose with no key and no forgery.
        //
        // The comparison is unsigned because a state number is a `uint64` on the
        // wire, which `UInt64` gives us for nothing where Kotlin needed
        // `compareUnsigned`. The shutdown number is the largest of them and is
        // dealt with above, before this can refuse it.
        guard instruction.newNumber > highestState else { return arrival(fresh: fresh) }

        if !holdsOrReturns(to: instruction.oldNumber) {
            staleFrames += 1
            lastStaleFrame = "old=\(instruction.oldNumber) new=\(instruction.newNumber) "
                + "held=\(heldState)"
            // Acknowledged *now*, not in `ackDelay`. The delay exists to
            // batch acknowledgements, which is right when one is merely
            // owed; here the far end is sending frames we cannot use and
            // will go on doing so until it learns which state we hold, so
            // every millisecond of batching is a millisecond of the screen
            // not moving. In Android's lab this turned a 1.3-second stall at
            // the start of every session into one round trip.
            pendingDataAck = true
            nextAckTime = now
            return arrival(fresh: fresh)
        }

        if !instruction.diff.isEmpty {
            try applyHostDiff(instruction.diff)
        }

        heldState = instruction.newNumber
        highestState = instruction.newNumber
        ackNumber = instruction.newNumber
        listener?.onStateReached(instruction.newNumber)
        // Every state we accept is worth saying so about, and within `ackDelay`
        // rather than whenever we next happen to send something. Mosh only marks
        // a *data* acknowledgement owed and can afford to: its client keeps a
        // history of screens, so a far end that has lost track of which state we
        // hold costs it nothing. We keep one screen and throw the frame away, so
        // being slow to say where we are is the one thing we cannot afford.
        pendingDataAck = true
        return arrival(fresh: fresh)
    }

    /// Whether a frame computed against state `old` can be applied: it is the
    /// state the screen holds, or one the screen can be put back to.
    ///
    /// We keep one state, the live terminal, so a diff against anything else
    /// is unusable and applying it would corrupt the screen. But we can be put
    /// back: if the screen can return to what this frame was computed against,
    /// the frame is applied on top and supersedes what we had, being the newer
    /// state.
    private func holdsOrReturns(to old: UInt64) -> Bool {
        if old == heldState { return true }
        guard listener?.onReturnToState(old) ?? false else { return false }
        returnedToState += 1
        heldState = old
        return true
    }

    /// Hands a frame's host diff to the listener.
    private func applyHostDiff(_ diff: Data) throws {
        // Consecutive host bytes go to the listener as one piece, and empty
        // ones not at all. A diff is a list of actions, and nothing stops a
        // far end making it thousands of tiny ones: each was a separate
        // entry in the screen's queue, all before the loop's next look at
        // how far behind the screen is. An audit on 30/10/2026 showed 24 KB
        // of valid diff making 4,096 empty entries. Same bytes, same order.
        var run = Data()
        for action in try MoshDiffs.decodeHostDiff(diff) {
            switch action {
            case .hostBytes(let bytes):
                run.append(bytes)
                continue
            case .resize(let width, let height):
                if !run.isEmpty { listener?.onHostBytes(run); run = Data() }
                listener?.onHostResize(width: width, height: height)
            case .echoAck(let number):
                if !run.isEmpty { listener?.onHostBytes(run); run = Data() }
                listener?.onEchoAck(number)
            }
        }
        if !run.isEmpty { listener?.onHostBytes(run) }
    }

    private func arrival(fresh: Bool) -> Arrival { fresh ? .fresh : .duplicate }

    // MARK: - The sender

    private func calculateTimers(now: MoshTime) throws {
        updateAssumedReceiver(now: now)
        user.dropThrough(sent[0].actionCount)

        if user.count != knownUserCount {
            knownUserCount = user.count
            lastUserAction = now
        }

        if pendingDataAck, nextAckTime > now + Self.ackDelay { nextAckTime = now + Self.ackDelay }

        let last = sent[sent.count - 1]
        let active = lastHeard + Self.activeRetryTimeout > now

        if user.count != last.actionCount {
            // Something typed that has not gone out yet: as soon as the frame
            // rate allows, but never within `sendMinDelay` of noticing it, so a
            // burst of keys becomes one packet.
            if mindelayClock == Self.never { mindelayClock = now }
            nextSendTime = max(mindelayClock + Self.sendMinDelay, last.timestamp + timing.sendInterval)
        } else if user.count != sent[assumedReceiver].actionCount, active {
            // Sent, not acknowledged, and the session is alive: keep offering it
            // at frame rate.
            let floor = mindelayClock == Self.never ? 0 : mindelayClock + Self.sendMinDelay
            nextSendTime = max(last.timestamp + timing.sendInterval, floor)
        } else if user.count != sent[0].actionCount, active {
            // Something older is still unacknowledged: retransmit on the
            // round-trip timeout.
            nextSendTime = last.timestamp + timing.retransmitTimeout + Self.ackDelay
        } else {
            nextSendTime = Self.never
        }

        if shutdownInProgress || ackNumber == Self.shutdownNumber {
            nextAckTime = last.timestamp + timing.sendInterval
        }
    }

    /// Gives recently sent states the benefit of the doubt, as mosh does,
    /// instead of assuming loss.
    private func updateAssumedReceiver(now: MoshTime) {
        assumedReceiver = 0
        let window = timing.retransmitTimeout + Self.ackDelay
        for index in 1..<max(sent.count, 1) {
            guard now - sent[index].timestamp < window else { return }
            assumedReceiver = index
        }
    }

    private func sendDiff(_ diff: Data, now: MoshTime) throws -> [Data] {
        let last = sent[sent.count - 1]
        let number: UInt64
        if shutdownInProgress {
            number = Self.shutdownNumber
        } else if user.count == last.actionCount {
            number = last.number
        } else {
            number = last.number + 1
        }

        if number == last.number {
            sent[sent.count - 1].timestamp = now
        } else {
            addSentState(SentState(timestamp: now, number: number, actionCount: user.count))
        }

        let datagrams = try sendInFragments(diff: diff, number: number, now: now)
        assumedReceiver = sent.count - 1
        nextAckTime = now + ackInterval(now: now)
        nextSendTime = Self.never
        mindelayClock = Self.never
        return datagrams
    }

    private func sendEmptyAck(now: MoshTime) throws -> [Data] {
        let number = shutdownInProgress ? Self.shutdownNumber : sent[sent.count - 1].number + 1
        addSentState(SentState(timestamp: now, number: number, actionCount: user.count))
        let datagrams = try sendInFragments(diff: Data(), number: number, now: now)
        nextAckTime = now + ackInterval(now: now)
        nextSendTime = Self.never
        return datagrams
    }

    /// How long until the next heartbeat, given how long it is since anything
    /// happened. Android's back-off, as `c3070dc` has it.
    ///
    /// ``ackInterval`` is mosh's own figure and the right one for a session in
    /// use: it tells the server we are here, and it holds the NAT mapping open
    /// on the way. An idle session that is still answered keeps it.
    ///
    /// While **nothing is coming back**, three seconds buys nothing: the server
    /// cannot be told anything, and all a probe can still do is notice the
    /// network returning. So it slows to an eighth of however long the silence
    /// has lasted, up to ``maximumAckInterval``: a minute into an outage it
    /// probes every eight seconds, eight minutes in every minute, and an hour
    /// costs 86 packets instead of 1200. That is what makes a session allowed
    /// to last hours affordable. Anything the person does resets it.
    private func ackInterval(now: MoshTime) -> MoshTime {
        // Nothing has ever answered: first contact, not an outage, and given up
        // on in seconds rather than backed off from.
        guard lastHeard != 0 else { return Self.ackInterval }
        let quiet = now - max(lastHeard, lastUserAction)
        return min(max(quiet / Self.backoffShare, Self.ackInterval), Self.maximumAckInterval)
    }

    private func sendInFragments(diff: Data, number: UInt64, now: MoshTime) throws -> [Data] {
        var instruction = MoshInstruction()
        instruction.oldNumber = sent[assumedReceiver].number
        instruction.newNumber = number
        instruction.ackNumber = ackNumber
        instruction.throwawayNumber = sent[0].number
        instruction.diff = diff
        instruction.chaff = Self.chaff()

        if number == Self.shutdownNumber { shutdownTries += 1 }
        pendingDataAck = false

        // The budget is what is left of the path MTU once the nonce, the
        // timestamps and the tag have taken their share; the fragment header
        // comes out of it inside the fragmenter.
        let budget = mtu - Self.nonceAndTimestamps - MoshOCB.tagLength
        return try fragmenter.fragments(of: instruction, budget: budget).map { fragment in
            let packet = MoshPacket(
                timestamp: MoshTiming.stamp(now),
                // Only the first datagram of a burst carries the reply: it is
                // consumed when it is used.
                timestampReply: timing.timestampReply(now: now),
                payload: fragment.encoded
            )
            return try crypto.seal(
                nonce: MoshNonce(sequence: try sequence.next(), toClient: false),
                plaintext: packet.encoded
            )
        }
    }

    private func addSentState(_ state: SentState) {
        sent.append(state)
        // Mosh's ceiling, and its way of keeping it: drop from the middle, where
        // a gap costs one retransmission, rather than the oldest, which
        // everything else is still measured against.
        if sent.count > Self.maximumSentStates { sent.remove(at: sent.count - 16) }
    }

    private func processAcknowledgement(_ ack: UInt64, now: MoshTime) {
        guard sent.contains(where: { $0.number == ack }) else { return }
        let before = sent.count
        sent.removeAll { $0.number < ack }
        if before != sent.count || ack == sent[0].number { lastRoundTrip = now }
        if ack == Self.shutdownNumber { shutdownAcknowledged = true }
        assumedReceiver = min(assumedReceiver, sent.count - 1)
    }

    /// Random padding, nought to sixteen bytes. It is not decoration: without it
    /// the length of a datagram tells an observer how much was typed, which is
    /// what a keystroke-timing attack is built on.
    private static func chaff() -> Data {
        let length = Int.random(in: 0...chaffMaximum)
        guard length > 0 else { return Data() }
        return Data((0..<length).map { _ in UInt8.random(in: 0...255) })
    }

    // MARK: - The figures, all of them mosh's

    /// The UDP payload we may fill, per address family.
    ///
    /// Mosh aims at a 1280-byte **IP datagram** — not a 1280-byte payload — and
    /// takes the IP and UDP headers out of it before anything else. Android's
    /// lab caught them getting this wrong: datagrams went out at up to 1308
    /// bytes on IPv4 and 1328 on IPv6, the second of which is over the minimum
    /// every IPv6 path is required to carry. Mosh's own comment explains why it
    /// stays low: tunnels and mobile networks drop more than Ethernet's 1500
    /// suggests, and it names a real network that dropped anything from 1320 up.
    ///
    /// For IPv4 it guesses the minimum header because fragmentation there is
    /// merely wasteful; for IPv6 it is deliberately pessimistic — 40 base, 16
    /// for two extension headers, 8 for UDP — because fragmentation there is not
    /// allowed on the path. The default is the IPv6 figure, which is safe on
    /// both, and ``useMTU(forIPv4:)`` raises it once the socket has said which
    /// family it got.
    static let ipv4MTU = 1280 - (20 + 8)
    static let ipv6MTU = 1280 - (40 + 16 + 8)
    static let defaultMTU = ipv6MTU

    /// Mosh's payload MTU of last resort, after the kernel refuses a datagram.
    static let fallbackMTU = 500

    static let sendMinDelay: MoshTime = 8
    static let ackDelay: MoshTime = 100
    static let ackInterval: MoshTime = 3_000

    /// The slowest the heartbeat gets while nothing answers. See
    /// ``ackInterval(now:)``.
    static let maximumAckInterval: MoshTime = 60_000

    /// The share of the silence the heartbeat is allowed to cost.
    static let backoffShare: MoshTime = 8
    static let activeRetryTimeout: MoshTime = 10_000
    static let portHopInterval: MoshTime = 10_000
    static let shutdownRetries = 16

    /// The state number that means "I am going away": all ones.
    static let shutdownNumber = UInt64.max

    static let never: MoshTime = .max

    private static let maximumSentStates = 32
    private static let chaffMaximum = 16
    private static let nonceAndTimestamps = MoshCrypto.nonceWireLength + 4
}
