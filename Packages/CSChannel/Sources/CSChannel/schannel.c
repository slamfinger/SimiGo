#define _CRT_SECURE_NO_WARNINGS
#include "vericarry_schannel.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define WIN32_LEAN_AND_MEAN
#define SECURITY_WIN32

#include <winsock2.h>
#include <windows.h>
#include <sspi.h>
#include <schannel.h>
#include <security.h>
#include <wincrypt.h>
#include <ncrypt.h>

// Older SDK headers do not name every SSPI status; the values are stable.
#ifndef SEC_E_OK
#define SEC_E_OK ((SECURITY_STATUS)0x00000000L)
#endif
#ifndef SEC_E_INSUFFICIENT_MEMORY
#define SEC_E_INSUFFICIENT_MEMORY ((SECURITY_STATUS)0x80090300L)
#endif
#ifndef SEC_E_INVALID_TOKEN
#define SEC_E_INVALID_TOKEN ((SECURITY_STATUS)0x80090308L)
#endif
#ifndef SEC_E_INCOMPLETE_MESSAGE
#define SEC_E_INCOMPLETE_MESSAGE ((SECURITY_STATUS)0x80090318L)
#endif
#ifndef SEC_E_ILLEGAL_MESSAGE
#define SEC_E_ILLEGAL_MESSAGE ((SECURITY_STATUS)0x80090326L)
#endif
#ifndef SEC_I_CONTINUE_NEEDED
#define SEC_I_CONTINUE_NEEDED ((SECURITY_STATUS)0x00090312L)
#endif
#ifndef SEC_I_COMPLETE_NEEDED
#define SEC_I_COMPLETE_NEEDED ((SECURITY_STATUS)0x00090313L)
#endif
#ifndef SEC_I_COMPLETE_AND_CONTINUE
#define SEC_I_COMPLETE_AND_CONTINUE ((SECURITY_STATUS)0x00090314L)
#endif
#ifndef SEC_I_CONTEXT_EXPIRED
#define SEC_I_CONTEXT_EXPIRED ((SECURITY_STATUS)0x00090317L)
#endif
#ifndef SEC_I_RENEGOTIATE
#define SEC_I_RENEGOTIATE ((SECURITY_STATUS)0x00090321L)
#endif
#ifndef SECPKG_ATTR_REMOTE_CERT_CONTEXT
#define SECPKG_ATTR_REMOTE_CERT_CONTEXT 83
#endif

struct vericarry_schannel_context {
    PCCERT_CONTEXT certificate;
    NCRYPT_PROV_HANDLE provider;
    NCRYPT_KEY_HANDLE key;
    CredHandle credential;
    int has_credential;
};

struct vericarry_schannel_session {
    CtxtHandle context;
    int has_context;
    /// Owned only by client sessions (tests); server sessions borrow the
    /// credential from `server_context`, whose lifetime the Swift wrapper
    /// keeps open until after this session is closed.
    CredHandle credential;
    int owns_credential;
    vericarry_schannel_context *server_context;
    SOCKET socket;
    SecPkgContext_StreamSizes sizes;
    unsigned char *incoming;
    size_t incoming_length;
    size_t incoming_capacity;
    unsigned char *plaintext;
    size_t plaintext_offset;
    size_t plaintext_length;
    size_t plaintext_capacity;
    int eof;
    int closed;
    /// SChannel security contexts are not documented as thread-safe; the send
    /// and receive paths call into the same context from different queues.
    SRWLOCK lock;
};

static void set_error(char *error, size_t capacity, const char *message) {
    if (!error || capacity == 0) return;
    strncpy(error, message, capacity - 1);
    error[capacity - 1] = '\0';
}

static void set_error_status(
    char *error, size_t capacity, const char *prefix, SECURITY_STATUS status) {
    if (!error || capacity == 0) return;
    snprintf(error, capacity, "%s (0x%08lx)", prefix, (unsigned long)status);
}

static int ensure_capacity(unsigned char **buffer, size_t *capacity, size_t needed) {
    if (needed <= *capacity) return 0;
    size_t next = *capacity ? *capacity : 16384;
    while (next < needed) {
        if (next > ((size_t)-1) / 2) return -1;
        next *= 2;
    }
    unsigned char *grown = (unsigned char *)realloc(*buffer, next);
    if (!grown) return -1;
    *buffer = grown;
    *capacity = next;
    return 0;
}

static int send_all(SOCKET socket, const void *buffer, size_t length) {
    const unsigned char *cursor = (const unsigned char *)buffer;
    while (length > 0) {
        int chunk = length > 0x40000000u ? 0x40000000 : (int)length;
        int sent = send(socket, (const char *)cursor, chunk, 0);
        if (sent <= 0) {
            if (sent < 0 && WSAGetLastError() == WSAEINTR) continue;
            return -1;
        }
        cursor += sent;
        length -= (size_t)sent;
    }
    return 0;
}

static int recv_some(SOCKET socket, unsigned char *buffer, size_t capacity) {
    for (;;) {
        int chunk = capacity > 0x40000000u ? 0x40000000 : (int)capacity;
        int got = recv(socket, (char *)buffer, chunk, 0);
        if (got > 0) return got;
        if (got == 0) return 0;
        if (WSAGetLastError() == WSAEINTR) continue;
        return -1;
    }
}

static void set_receive_timeout(SOCKET socket, DWORD milliseconds) {
    DWORD timeout = milliseconds;
    setsockopt(
        socket, SOL_SOCKET, SO_RCVTIMEO,
        (const char *)&timeout, (int)sizeof(timeout));
}

static void make_key_name(WCHAR *buffer, size_t capacity) {
    static LONG counter = 0;
    LONG sequence = InterlockedIncrement(&counter);
    swprintf(
        buffer, capacity, L"VeriCarryLOCALB-%lu-%ld-%lu",
        (unsigned long)GetCurrentProcessId(), (long)sequence,
        (unsigned long)GetTickCount());
}

static void destroy_session(vericarry_schannel_session *session) {
    if (!session) return;
    if (session->has_context) {
        DeleteSecurityContext(&session->context);
        session->has_context = 0;
    }
    if (session->owns_credential) {
        FreeCredentialsHandle(&session->credential);
        session->owns_credential = 0;
    }
    free(session->incoming);
    free(session->plaintext);
    free(session);
}

vericarry_schannel_context *vericarry_schannel_context_create(
    const unsigned char *certificate_der, size_t certificate_len,
    const unsigned char *private_key_der, size_t private_key_len,
    char *error, size_t error_capacity) {
    if (!certificate_der || certificate_len == 0 || certificate_len > 0x7fffffff
        || !private_key_der || private_key_len == 0 || private_key_len > 0x7fffffff) {
        set_error(error, error_capacity, "certificate and key DER are required");
        return NULL;
    }
    vericarry_schannel_context *context =
        (vericarry_schannel_context *)calloc(1, sizeof(*context));
    if (!context) {
        set_error(error, error_capacity, "out of memory");
        return NULL;
    }

    context->certificate = CertCreateCertificateContext(
        X509_ASN_ENCODING | PKCS_7_ASN_ENCODING,
        certificate_der, (DWORD)certificate_len);
    if (!context->certificate) {
        set_error(error, error_capacity,
            "certificate is not a DER X.509 certificate");
        vericarry_schannel_context_destroy(context);
        return NULL;
    }

    SECURITY_STATUS status = NCryptOpenStorageProvider(
        &context->provider, MS_KEY_STORAGE_PROVIDER, 0);
    if (status != ERROR_SUCCESS) {
        set_error_status(error, error_capacity,
            "NCryptOpenStorageProvider failed", status);
        vericarry_schannel_context_destroy(context);
        return NULL;
    }

    // SChannel takes a server credential in lsass, which can only open a
    // named key the KSP stores — an ephemeral key makes
    // AcquireCredentialsHandle fail with SEC_E_NO_CREDENTIALS. The name is
    // unique per context and the key is deleted when the context is torn
    // down. shortcut: a hard crash leaves the key in the user's KSP; sweep
    // the VeriCarryLOCALB- prefix if that ever becomes noisy.
    WCHAR key_name[96];
    make_key_name(key_name, sizeof(key_name) / sizeof(key_name[0]));
    NCryptBuffer name_buffer;
    name_buffer.BufferType = NCRYPTBUFFER_PKCS_KEY_NAME;
    name_buffer.cbBuffer = (ULONG)((wcslen(key_name) + 1) * sizeof(WCHAR));
    name_buffer.pvBuffer = (PVOID)key_name;
    NCryptBufferDesc name_list;
    name_list.ulVersion = NCRYPTBUFFER_VERSION;
    name_list.cBuffers = 1;
    name_list.pBuffers = &name_buffer;

    status = NCryptImportKey(
        context->provider, 0, NCRYPT_PKCS8_PRIVATE_KEY_BLOB, &name_list,
        &context->key, (PBYTE)private_key_der, (DWORD)private_key_len,
        NCRYPT_OVERWRITE_KEY_FLAG | NCRYPT_DO_NOT_FINALIZE_FLAG
            | NCRYPT_SILENT_FLAG);
    if (status != ERROR_SUCCESS) {
        set_error_status(error, error_capacity,
            "NCryptImportKey failed", status);
        vericarry_schannel_context_destroy(context);
        return NULL;
    }

    DWORD usage = NCRYPT_ALLOW_ALL_USAGES;
    status = NCryptSetProperty(
        context->key, NCRYPT_KEY_USAGE_PROPERTY, (PBYTE)&usage,
        sizeof(usage), 0);
    if (status != ERROR_SUCCESS) {
        set_error_status(error, error_capacity,
            "NCryptSetProperty(key usage) failed", status);
        vericarry_schannel_context_destroy(context);
        return NULL;
    }
    status = NCryptFinalizeKey(context->key, NCRYPT_SILENT_FLAG);
    if (status != ERROR_SUCCESS) {
        set_error_status(error, error_capacity,
            "NCryptFinalizeKey failed", status);
        vericarry_schannel_context_destroy(context);
        return NULL;
    }

    // What lets lsass find that key: the provider info names the storage
    // provider and container, the same shape a PFX import writes for a CNG
    // key. The handle property is for this process; both properties point at
    // the same key, so the cert context must not own the handle.
    CRYPT_KEY_PROV_INFO prov_info;
    memset(&prov_info, 0, sizeof(prov_info));
    prov_info.pwszContainerName = key_name;
    prov_info.pwszProvName = (LPWSTR)MS_KEY_STORAGE_PROVIDER;
    prov_info.dwProvType = 0;
    prov_info.dwFlags = 0;
    prov_info.dwKeySpec = 0;
    if (!CertSetCertificateContextProperty(
            context->certificate, CERT_KEY_PROV_INFO_PROP_ID, 0, &prov_info)) {
        set_error_status(error, error_capacity,
            "CertSetCertificateContextProperty failed",
            (SECURITY_STATUS)GetLastError());
        vericarry_schannel_context_destroy(context);
        return NULL;
    }
    CERT_KEY_CONTEXT key_context;
    memset(&key_context, 0, sizeof(key_context));
    key_context.cbSize = sizeof(key_context);
    key_context.hNCryptKey = context->key;
    key_context.dwKeySpec = CERT_NCRYPT_KEY_SPEC;
    if (!CertSetCertificateContextProperty(
            context->certificate, CERT_KEY_CONTEXT_PROP_ID,
            CERT_STORE_NO_CRYPT_RELEASE_FLAG, &key_context)) {
        set_error_status(error, error_capacity,
            "CertSetCertificateContextProperty(key) failed",
            (SECURITY_STATUS)GetLastError());
        vericarry_schannel_context_destroy(context);
        return NULL;
    }

    SCHANNEL_CRED credential;
    memset(&credential, 0, sizeof(credential));
    credential.dwVersion = SCHANNEL_CRED_VERSION;
    credential.cCreds = 1;
    credential.paCred = &context->certificate;
    credential.dwFlags = SCH_CRED_NO_SYSTEM_MAPPER;
    TimeStamp expiry;
    status = AcquireCredentialsHandleW(
        NULL, UNISP_NAME_W, SECPKG_CRED_INBOUND, NULL, &credential,
        NULL, NULL, &context->credential, &expiry);
    if (status != SEC_E_OK) {
        set_error_status(error, error_capacity,
            "AcquireCredentialsHandle failed", status);
        vericarry_schannel_context_destroy(context);
        return NULL;
    }
    context->has_credential = 1;
    return context;
}

void vericarry_schannel_context_destroy(vericarry_schannel_context *context) {
    if (!context) return;
    if (context->has_credential) {
        FreeCredentialsHandle(&context->credential);
        context->has_credential = 0;
    }
    if (context->certificate) {
        CertFreeCertificateContext(context->certificate);
        context->certificate = NULL;
    }
    if (context->key) {
        // Delete the persisted key; on success this frees the handle too.
        if (NCryptDeleteKey(context->key, NCRYPT_SILENT_FLAG) != ERROR_SUCCESS) {
            NCryptFreeObject((NCRYPT_HANDLE)context->key);
        }
        context->key = 0;
    }
    if (context->provider) {
        NCryptFreeObject((NCRYPT_HANDLE)context->provider);
        context->provider = 0;
    }
    free(context);
}

static int handshake(
    vericarry_schannel_session *session, int is_server,
    char *error, size_t error_capacity) {
    ULONG flags;
    if (is_server) {
        flags = ASC_REQ_STREAM | ASC_REQ_REPLAY_DETECT | ASC_REQ_SEQUENCE_DETECT
            | ASC_REQ_CONFIDENTIALITY | ASC_REQ_ALLOCATE_MEMORY;
    } else {
        flags = ISC_REQ_STREAM | ISC_REQ_REPLAY_DETECT | ISC_REQ_SEQUENCE_DETECT
            | ISC_REQ_CONFIDENTIALITY | ISC_REQ_MANUAL_CRED_VALIDATION
            | ISC_REQ_ALLOCATE_MEMORY;
    }

    int first = 1;
    int context_ready = 0;
    for (;;) {
        SecBuffer input_buffers[2];
        SecBufferDesc input_desc;
        PSecBufferDesc input_ptr = NULL;
        // The client's first call creates a token with no input; every other
        // call takes the peer's handshake token.
        if (is_server || !first) {
            if (session->incoming_length == 0) {
                if (ensure_capacity(
                        &session->incoming, &session->incoming_capacity, 16384) != 0) {
                    set_error(error, error_capacity, "out of memory");
                    return -1;
                }
                int got = recv_some(
                    session->socket, session->incoming, session->incoming_capacity);
                if (got <= 0) {
                    set_error(error, error_capacity,
                        "peer closed during the TLS handshake");
                    return -1;
                }
                session->incoming_length = (size_t)got;
            }
            input_buffers[0].BufferType = SECBUFFER_TOKEN;
            input_buffers[0].pvBuffer = session->incoming;
            input_buffers[0].cbBuffer = (unsigned long)session->incoming_length;
            input_buffers[1].BufferType = SECBUFFER_EMPTY;
            input_buffers[1].pvBuffer = NULL;
            input_buffers[1].cbBuffer = 0;
            input_desc.ulVersion = SECBUFFER_VERSION;
            input_desc.cBuffers = 2;
            input_desc.pBuffers = input_buffers;
            input_ptr = &input_desc;
        }

        SecBuffer output_buffer;
        output_buffer.BufferType = SECBUFFER_TOKEN;
        output_buffer.pvBuffer = NULL;
        output_buffer.cbBuffer = 0;
        SecBufferDesc output_desc;
        output_desc.ulVersion = SECBUFFER_VERSION;
        output_desc.cBuffers = 1;
        output_desc.pBuffers = &output_buffer;

        ULONG attributes = 0;
        TimeStamp expiry;
        SECURITY_STATUS status;
        PCtxtHandle existing = context_ready ? &session->context : NULL;
        if (is_server) {
            PCredHandle credential = &session->server_context->credential;
            status = AcceptSecurityContext(
                credential, existing, input_ptr, flags, SECURITY_NATIVE_DREP,
                &session->context, &output_desc, &attributes, &expiry);
        } else {
            status = InitializeSecurityContextW(
                &session->credential, existing,
                first ? L"localhost" : NULL, flags, 0, SECURITY_NATIVE_DREP,
                input_ptr, 0, &session->context, &output_desc,
                &attributes, &expiry);
        }
        first = 0;

        if (status == SEC_E_INCOMPLETE_MESSAGE) {
            // A handshake message split across TCP segments: keep every byte
            // received so far and retry once more has arrived.
            if (output_buffer.pvBuffer) FreeContextBuffer(output_buffer.pvBuffer);
            if (ensure_capacity(
                    &session->incoming, &session->incoming_capacity,
                    session->incoming_length + 16384) != 0) {
                set_error(error, error_capacity, "out of memory");
                return -1;
            }
            int got = recv_some(
                session->socket, session->incoming + session->incoming_length,
                session->incoming_capacity - session->incoming_length);
            if (got <= 0) {
                set_error(error, error_capacity,
                    "peer closed during the TLS handshake");
                return -1;
            }
            session->incoming_length += (size_t)got;
            continue;
        }
        context_ready = 1;
        session->has_context = 1;

        if (!(status == SEC_E_OK
              || status == SEC_I_CONTINUE_NEEDED
              || status == SEC_I_COMPLETE_NEEDED
              || status == SEC_I_COMPLETE_AND_CONTINUE)) {
            if (output_buffer.pvBuffer) FreeContextBuffer(output_buffer.pvBuffer);
            set_error_status(
                error, error_capacity,
                is_server ? "SChannel accept failed" : "SChannel connect failed",
                status);
            return -1;
        }

        if (output_buffer.pvBuffer && output_buffer.cbBuffer > 0) {
            if (send_all(
                    session->socket, output_buffer.pvBuffer,
                    output_buffer.cbBuffer) != 0) {
                FreeContextBuffer(output_buffer.pvBuffer);
                set_error(error, error_capacity,
                    "TLS handshake write failed");
                return -1;
            }
        }
        if (output_buffer.pvBuffer) FreeContextBuffer(output_buffer.pvBuffer);

        // Bytes past the handshake token stay for the record layer.
        if (input_ptr) {
            if (input_buffers[1].BufferType == SECBUFFER_EXTRA
                && input_buffers[1].cbBuffer > 0
                && input_buffers[1].cbBuffer <= session->incoming_length) {
                size_t extra = (size_t)input_buffers[1].cbBuffer;
                memmove(
                    session->incoming,
                    session->incoming + (session->incoming_length - extra),
                    extra);
                session->incoming_length = extra;
            } else {
                session->incoming_length = 0;
            }
        }

        if (status == SEC_E_OK) break;
    }

    SecPkgContext_StreamSizes sizes;
    SECURITY_STATUS status = QueryContextAttributesW(
        &session->context, SECPKG_ATTR_STREAM_SIZES, &sizes);
    if (status != SEC_E_OK) {
        set_error_status(error, error_capacity,
            "QueryContextAttributes(STREAM_SIZES) failed", status);
        return -1;
    }
    session->sizes = sizes;
    return 0;
}

vericarry_schannel_session *vericarry_schannel_accept(
    vericarry_schannel_context *context, uintptr_t socket_value,
    char *error, size_t error_capacity) {
    if (!context || !context->has_credential) {
        set_error(error, error_capacity, "SChannel context is not valid");
        return NULL;
    }
    vericarry_schannel_session *session =
        (vericarry_schannel_session *)calloc(1, sizeof(*session));
    if (!session) {
        set_error(error, error_capacity, "out of memory");
        return NULL;
    }
    session->socket = (SOCKET)socket_value;
    session->server_context = context;
    InitializeSRWLock(&session->lock);

    // A peer that never finishes its handshake must not hold this thread for
    // the life of the process; the timeout covers the handshake and is
    // cleared once the session is up.
    set_receive_timeout(session->socket, 15000);
    int result = handshake(session, 1, error, error_capacity);
    set_receive_timeout(session->socket, 0);
    if (result != 0) {
        destroy_session(session);
        return NULL;
    }
    return session;
}

vericarry_schannel_session *vericarry_schannel_connect(
    uintptr_t socket_value, char *error, size_t error_capacity) {
    vericarry_schannel_session *session =
        (vericarry_schannel_session *)calloc(1, sizeof(*session));
    if (!session) {
        set_error(error, error_capacity, "out of memory");
        return NULL;
    }
    session->socket = (SOCKET)socket_value;
    session->owns_credential = 1;
    InitializeSRWLock(&session->lock);

    SCHANNEL_CRED credential;
    memset(&credential, 0, sizeof(credential));
    credential.dwVersion = SCHANNEL_CRED_VERSION;
    credential.dwFlags =
        SCH_CRED_NO_DEFAULT_CREDS | SCH_CRED_MANUAL_CRED_VALIDATION;
    TimeStamp expiry;
    SECURITY_STATUS status = AcquireCredentialsHandleW(
        NULL, UNISP_NAME_W, SECPKG_CRED_OUTBOUND, NULL, &credential,
        NULL, NULL, &session->credential, &expiry);
    if (status != SEC_E_OK) {
        session->owns_credential = 0;
        set_error_status(error, error_capacity,
            "AcquireCredentialsHandle failed", status);
        destroy_session(session);
        return NULL;
    }

    set_receive_timeout(session->socket, 15000);
    int result = handshake(session, 0, error, error_capacity);
    set_receive_timeout(session->socket, 0);
    if (result != 0) {
        destroy_session(session);
        return NULL;
    }
    return session;
}

static int decrypt_more(
    vericarry_schannel_session *session, char *error, size_t error_capacity) {
    for (;;) {
        if (session->incoming_length == 0) {
            if (ensure_capacity(
                    &session->incoming, &session->incoming_capacity, 16384) != 0) {
                set_error(error, error_capacity, "out of memory");
                return -1;
            }
            int got = recv_some(
                session->socket, session->incoming,
                session->incoming_capacity - session->incoming_length);
            if (got == 0) {
                session->eof = 1;
                return 0;
            }
            if (got < 0) {
                set_error(error, error_capacity, "recv failed during TLS session");
                return -1;
            }
            session->incoming_length += (size_t)got;
        }

        SecBuffer buffers[4];
        for (int i = 0; i < 4; i++) {
            buffers[i].BufferType = SECBUFFER_EMPTY;
            buffers[i].pvBuffer = NULL;
            buffers[i].cbBuffer = 0;
        }
        buffers[0].BufferType = SECBUFFER_DATA;
        buffers[0].pvBuffer = session->incoming;
        buffers[0].cbBuffer = (unsigned long)session->incoming_length;
        SecBufferDesc desc;
        desc.ulVersion = SECBUFFER_VERSION;
        desc.cBuffers = 4;
        desc.pBuffers = buffers;

        AcquireSRWLockExclusive(&session->lock);
        SECURITY_STATUS status = DecryptMessage(&session->context, &desc, 0, NULL);
        if (status == SEC_E_OK) {
            unsigned char *data = NULL;
            unsigned long data_length = 0;
            unsigned char *extra = NULL;
            unsigned long extra_length = 0;
            for (int i = 0; i < 4; i++) {
                if (buffers[i].BufferType == SECBUFFER_DATA && data == NULL) {
                    data = (unsigned char *)buffers[i].pvBuffer;
                    data_length = buffers[i].cbBuffer;
                } else if (buffers[i].BufferType == SECBUFFER_EXTRA) {
                    extra = (unsigned char *)buffers[i].pvBuffer;
                    extra_length = buffers[i].cbBuffer;
                }
            }
            if (data_length > 0) {
                if (ensure_capacity(
                        &session->plaintext, &session->plaintext_capacity,
                        data_length) != 0) {
                    ReleaseSRWLockExclusive(&session->lock);
                    set_error(error, error_capacity, "out of memory");
                    return -1;
                }
                memcpy(session->plaintext, data, data_length);
                session->plaintext_offset = 0;
                session->plaintext_length = data_length;
            }
            if (extra && extra_length > 0) {
                memmove(session->incoming, extra, extra_length);
                session->incoming_length = extra_length;
            } else {
                session->incoming_length = 0;
            }
            ReleaseSRWLockExclusive(&session->lock);
            if (session->plaintext_length > 0) return 1;
            // A record with no application data (a control message) is not a
            // read result; keep going.
            continue;
        }
        ReleaseSRWLockExclusive(&session->lock);
        if (status == SEC_E_INCOMPLETE_MESSAGE) {
            size_t need = session->incoming_length + 16384;
            if (ensure_capacity(
                    &session->incoming, &session->incoming_capacity, need) != 0) {
                set_error(error, error_capacity, "out of memory");
                return -1;
            }
            int got = recv_some(
                session->socket, session->incoming + session->incoming_length,
                session->incoming_capacity - session->incoming_length);
            if (got == 0) {
                session->eof = 1;
                return 0;
            }
            if (got < 0) {
                set_error(error, error_capacity, "recv failed during TLS session");
                return 0;
            }
            session->incoming_length += (size_t)got;
            continue;
        }
        if (status == SEC_I_CONTEXT_EXPIRED) {
            session->eof = 1;
            return 0;
        }
        if (status == SEC_I_RENEGOTIATE) {
            set_error(error, error_capacity,
                "TLS renegotiation is not supported");
            return -1;
        }
        set_error_status(error, error_capacity, "DecryptMessage failed", status);
        return -1;
    }
}

int vericarry_schannel_session_read(
    vericarry_schannel_session *session, unsigned char *buffer, size_t capacity,
    char *error, size_t error_capacity) {
    if (!session || !session->has_context) {
        set_error(error, error_capacity, "TLS session is not open");
        return -1;
    }
    if (capacity == 0) return 0;
    if (session->plaintext_offset >= session->plaintext_length) {
        if (session->eof) return 0;
        session->plaintext_offset = 0;
        session->plaintext_length = 0;
        int result = decrypt_more(session, error, error_capacity);
        if (result <= 0) return result;
    }
    size_t available = session->plaintext_length - session->plaintext_offset;
    size_t count = available < capacity ? available : capacity;
    memcpy(buffer, session->plaintext + session->plaintext_offset, count);
    session->plaintext_offset += count;
    if (session->plaintext_offset >= session->plaintext_length) {
        session->plaintext_offset = 0;
        session->plaintext_length = 0;
    }
    return (int)count;
}

int vericarry_schannel_session_write(
    vericarry_schannel_session *session, const unsigned char *buffer, size_t length,
    char *error, size_t error_capacity) {
    if (!session || !session->has_context) {
        set_error(error, error_capacity, "TLS session is not open");
        return -1;
    }
    if (length == 0) return 0;
    unsigned long maximum = session->sizes.cbMaximumMessage;
    while (length > 0) {
        unsigned long chunk = maximum > 0 && length > maximum
            ? maximum : (unsigned long)length;
        size_t total = (size_t)session->sizes.cbHeader + chunk
            + (size_t)session->sizes.cbTrailer;
        unsigned char *record = (unsigned char *)malloc(total);
        if (!record) {
            set_error(error, error_capacity, "out of memory");
            return -1;
        }
        memcpy(record + session->sizes.cbHeader, buffer, chunk);

        SecBuffer buffers[3];
        buffers[0].BufferType = SECBUFFER_STREAM_HEADER;
        buffers[0].pvBuffer = record;
        buffers[0].cbBuffer = session->sizes.cbHeader;
        buffers[1].BufferType = SECBUFFER_DATA;
        buffers[1].pvBuffer = record + session->sizes.cbHeader;
        buffers[1].cbBuffer = chunk;
        buffers[2].BufferType = SECBUFFER_STREAM_TRAILER;
        buffers[2].pvBuffer = record + session->sizes.cbHeader + chunk;
        buffers[2].cbBuffer = session->sizes.cbTrailer;
        SecBufferDesc desc;
        desc.ulVersion = SECBUFFER_VERSION;
        desc.cBuffers = 3;
        desc.pBuffers = buffers;

        AcquireSRWLockExclusive(&session->lock);
        SECURITY_STATUS status = EncryptMessage(&session->context, 0, &desc, 0);
        ReleaseSRWLockExclusive(&session->lock);
        if (status != SEC_E_OK) {
            free(record);
            set_error_status(error, error_capacity, "EncryptMessage failed", status);
            return -1;
        }
        int failed = 0;
        for (int i = 0; i < 3; i++) {
            if (buffers[i].pvBuffer && buffers[i].cbBuffer > 0
                && send_all(session->socket, buffers[i].pvBuffer,
                            buffers[i].cbBuffer) != 0) {
                failed = 1;
                break;
            }
        }
        free(record);
        if (failed) {
            set_error(error, error_capacity, "TLS write failed");
            return -1;
        }
        buffer += chunk;
        length -= chunk;
    }
    return 0;
}

int vericarry_schannel_session_peer_certificate_der(
    vericarry_schannel_session *session, unsigned char *buffer, size_t capacity) {
    if (!session || !session->has_context) return -1;
    PCCERT_CONTEXT remote = NULL;
    SECURITY_STATUS status = QueryContextAttributesW(
        &session->context, SECPKG_ATTR_REMOTE_CERT_CONTEXT, &remote);
    if (status != SEC_E_OK || !remote) return -1;
    int length = (int)remote->cbCertEncoded;
    if (buffer && capacity >= (size_t)length) {
        memcpy(buffer, remote->pbCertEncoded, remote->cbCertEncoded);
    }
    CertFreeCertificateContext(remote);
    return length;
}

void vericarry_schannel_session_close(vericarry_schannel_session *session) {
    if (!session) return;
    if (session->closed) return;
    session->closed = 1;

    if (session->has_context) {
        // Best-effort close_notify: apply the shutdown token, then run the
        // handshake function with empty buffers to produce the alert record.
        DWORD shutdown_type = SCHANNEL_SHUTDOWN;
        SecBuffer shutdown_buffer;
        shutdown_buffer.BufferType = SECBUFFER_TOKEN;
        shutdown_buffer.pvBuffer = &shutdown_type;
        shutdown_buffer.cbBuffer = (unsigned long)sizeof(shutdown_type);
        SecBufferDesc shutdown_desc;
        shutdown_desc.ulVersion = SECBUFFER_VERSION;
        shutdown_desc.cBuffers = 1;
        shutdown_desc.pBuffers = &shutdown_buffer;

        AcquireSRWLockExclusive(&session->lock);
        if (ApplyControlToken(&session->context, &shutdown_desc) == SEC_E_OK) {
            for (int attempt = 0; attempt < 4; attempt++) {
                SecBuffer input;
                input.BufferType = SECBUFFER_EMPTY;
                input.pvBuffer = NULL;
                input.cbBuffer = 0;
                SecBufferDesc input_desc;
                input_desc.ulVersion = SECBUFFER_VERSION;
                input_desc.cBuffers = 1;
                input_desc.pBuffers = &input;

                SecBuffer output;
                output.BufferType = SECBUFFER_TOKEN;
                output.pvBuffer = NULL;
                output.cbBuffer = 0;
                SecBufferDesc output_desc;
                output_desc.ulVersion = SECBUFFER_VERSION;
                output_desc.cBuffers = 1;
                output_desc.pBuffers = &output;

                ULONG attributes = 0;
                TimeStamp expiry;
                SECURITY_STATUS status;
                if (session->owns_credential) {
                    status = InitializeSecurityContextW(
                        &session->credential, &session->context, NULL,
                        ISC_REQ_STREAM | ISC_REQ_REPLAY_DETECT
                            | ISC_REQ_SEQUENCE_DETECT | ISC_REQ_CONFIDENTIALITY
                            | ISC_REQ_MANUAL_CRED_VALIDATION
                            | ISC_REQ_ALLOCATE_MEMORY,
                        0, SECURITY_NATIVE_DREP,
                        &input_desc, 0, &session->context,
                        &output_desc, &attributes, &expiry);
                } else {
                    status = AcceptSecurityContext(
                        &session->server_context->credential, &session->context,
                        &input_desc,
                        ASC_REQ_STREAM | ASC_REQ_REPLAY_DETECT
                            | ASC_REQ_SEQUENCE_DETECT | ASC_REQ_CONFIDENTIALITY
                            | ASC_REQ_ALLOCATE_MEMORY,
                        SECURITY_NATIVE_DREP,
                        &session->context, &output_desc, &attributes, &expiry);
                }
                if (output.pvBuffer && output.cbBuffer > 0) {
                    send_all(session->socket, output.pvBuffer, output.cbBuffer);
                }
                if (output.pvBuffer) FreeContextBuffer(output.pvBuffer);
                if (status != SEC_I_CONTINUE_NEEDED) {
                    break;
                }
            }
        }
        ReleaseSRWLockExclusive(&session->lock);
    }
    destroy_session(session);
}
