#ifndef VERICARRY_SCHANNEL_H
#define VERICARRY_SCHANNEL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// An SChannel server credential: one certificate DER, its PKCS#8 private key
/// DER, and the SCHANNEL_CRED built from them. SChannel acquires the server
/// credential in lsass, which can only open a persisted key, so the private
/// key is imported into the current user's Microsoft Software KSP under a
/// unique name and deleted when the context is destroyed.
typedef struct vericarry_schannel_context vericarry_schannel_context;

/// One accepted connection: the security context, the per-record buffers, and
/// decrypted bytes not yet returned to the caller.
typedef struct vericarry_schannel_session vericarry_schannel_session;

vericarry_schannel_context *vericarry_schannel_context_create(
    const unsigned char *certificate_der, size_t certificate_len,
    const unsigned char *private_key_der, size_t private_key_len,
    char *error, size_t error_capacity);

void vericarry_schannel_context_destroy(vericarry_schannel_context *context);

/// Runs the server-side handshake on an accepted socket. `socket_value` is a
/// Winsock SOCKET cast to uintptr_t (it is pointer-sized on 64-bit Windows).
/// Returns NULL on failure and writes a human-readable reason into `error`.
vericarry_schannel_session *vericarry_schannel_accept(
    vericarry_schannel_context *context, uintptr_t socket_value,
    char *error, size_t error_capacity);

/// Client-side handshake on an already connected socket (tests only).
vericarry_schannel_session *vericarry_schannel_connect(
    uintptr_t socket_value, char *error, size_t error_capacity);

/// Reads decrypted application bytes. Returns > 0 for bytes, 0 when the peer
/// closed (close_notify or TCP close), -1 on error.
int vericarry_schannel_session_read(
    vericarry_schannel_session *session, unsigned char *buffer, size_t capacity,
    char *error, size_t error_capacity);

/// Encrypts and sends everything, splitting into records as needed.
/// Returns 0 on success, -1 on error.
int vericarry_schannel_session_write(
    vericarry_schannel_session *session, const unsigned char *buffer, size_t length,
    char *error, size_t error_capacity);

/// Copies the peer certificate DER into `buffer` and returns its length.
/// With `buffer == NULL` (or a buffer that is too small) it returns the
/// required length without copying. Returns -1 on error.
int vericarry_schannel_session_peer_certificate_der(
    vericarry_schannel_session *session, unsigned char *buffer, size_t capacity);

/// Sends close_notify when the handshake completed and frees the session.
/// It does not close the socket; the caller owns that.
void vericarry_schannel_session_close(vericarry_schannel_session *session);

#ifdef __cplusplus
}
#endif

#endif
