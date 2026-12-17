#ifndef VERICARRY_PLATFORM_SECRET_H
#define VERICARRY_PLATFORM_SECRET_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define VC_SECRET_OK 0
#define VC_SECRET_NOT_FOUND 1
#define VC_SECRET_UNAVAILABLE 2
#define VC_SECRET_ERROR 3

/// Windows DPAPI. The returned buffer is allocated with `malloc` and is
/// released with `vc_secret_free`. Other platforms return UNAVAILABLE.
int vc_dpapi_protect(
    const unsigned char *input, size_t input_len,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity);

int vc_dpapi_unprotect(
    const unsigned char *input, size_t input_len,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity);

/// Linux Secret Service via libsecret. `name` is the credential id stored as
/// the `credential` attribute under schema `com.vericarry.cloud-api`.
int vc_keyring_store(
    const char *name, const char *value,
    char *error, size_t error_capacity);

int vc_keyring_lookup(
    const char *name, char **value_out,
    char *error, size_t error_capacity);

int vc_keyring_clear(
    const char *name, char *error, size_t error_capacity);

int vc_keyring_list(
    char ***names_out, size_t *count_out,
    char *error, size_t error_capacity);

void vc_secret_free(void *pointer);
void vc_secret_free_names(char **names, size_t count);

#ifdef __cplusplus
}
#endif

#endif
