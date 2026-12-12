// SPDX-License-Identifier: GPL-3.0-or-later

import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A photo or video from the library, as a file of ours that can be uploaded
/// like any other.
///
/// Android needs none of this: its upload button opens the system's content
/// picker, and that picker has the gallery in it. The Files picker iOS gives
/// the same button does not — Photos is not a file provider — so the library
/// is a second source here, reached through `PhotosPicker`.
///
/// Nothing in this file converts anything. Which format arrives is iOS's
/// decision, steered by the picker's `preferredItemEncoding`: `.current` hands
/// over the file as it is in the library, HEIC included, and `.compatible`
/// lets iOS transcode HEIC to JPEG and HEVC to H.264 the way it does when
/// photos are copied to a PC. What is already compatible comes through
/// untouched either way. EXIF, location included, stays in the file: the
/// person chose to send the photo, and a file manager sends files as they are.
struct PickedPhoto: Transferable {

    let url: URL

    /// Image first. A Live Photo offers a still and a short movie, and the
    /// still is what "a photo" means; a plain video offers no image type, so
    /// it falls through to the second representation.
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try PickedPhoto(keeping: received.file)
        }
        FileRepresentation(importedContentType: .movie) { received in
            try PickedPhoto(keeping: received.file)
        }
    }

    /// The file `received` points to is only lent: the system deletes it when
    /// the closure returns. Each one gets a folder of its own so that two
    /// pictures with the same name — the library is full of `IMG_0001` from
    /// different phones — keep the name they came with.
    private init(keeping lent: URL) throws {
        let folder = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kept = folder.appendingPathComponent(lent.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: lent, to: kept)
        } catch {
            try FileManager.default.copyItem(at: lent, to: kept)
        }
        url = kept
    }

    /// Where the copies wait for their upload.
    static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("picked-photos", isDirectory: true)

    /// Whether a URL is one of these copies rather than a file the person
    /// picked in Files, which must never be deleted.
    static func isPicked(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/")
    }

    /// Drops a copy once its upload is over, or once it is not going to
    /// happen. A video can be gigabytes, and until this runs it is on the
    /// phone twice.
    static func discard(_ url: URL) {
        guard isPicked(url) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Everything left over from a run that ended mid-upload. Called at launch,
    /// when nothing can be using them.
    static func sweep() {
        try? FileManager.default.removeItem(at: folder)
    }
}
