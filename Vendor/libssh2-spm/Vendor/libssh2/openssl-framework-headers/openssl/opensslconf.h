/* SSHBorg: openssl-spm 4.x ships OpenSSL as libssl.framework, whose headers
 * libssh2's <openssl/...> includes do not reach. See ../README.md. */
#include <libssl/openssl/opensslconf.h>
