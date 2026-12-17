#include "vericarry_platform_secret.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void set_error(char *error, size_t capacity, const char *message) {
    if (!error || capacity == 0) return;
    if (!message) message = "unknown error";
    snprintf(error, capacity, "%s", message);
}

void vc_secret_free(void *pointer) {
    free(pointer);
}

void vc_secret_free_names(char **names, size_t count) {
    if (!names) return;
    for (size_t i = 0; i < count; i++) free(names[i]);
    free(names);
}

#ifdef _WIN32

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <dpapi.h>
#include <wincrypt.h>

static int dpapi_transform(
    const unsigned char *input, size_t input_len, int protect,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity) {
    if (output) *output = NULL;
    if (output_len) *output_len = 0;
    if (!input || !output || !output_len || input_len > 0xFFFFFFFFu) {
        set_error(error, error_capacity, "invalid DPAPI input");
        return VC_SECRET_UNAVAILABLE;
    }

    DATA_BLOB source;
    source.pbData = (BYTE *)input;
    source.cbData = (DWORD)input_len;
    DATA_BLOB result;
    result.pbData = NULL;
    result.cbData = 0;

    BOOL ok;
    if (protect) {
        ok = CryptProtectData(
            &source, L"VeriCarry", NULL, NULL, NULL,
            CRYPTPROTECT_UI_FORBIDDEN, &result);
    } else {
        ok = CryptUnprotectData(
            &source, NULL, NULL, NULL, NULL,
            CRYPTPROTECT_UI_FORBIDDEN, &result);
    }
    if (!ok) {
        snprintf(
            error, error_capacity, "%s failed (Win32 error %lu)",
            protect ? "CryptProtectData" : "CryptUnprotectData",
            (unsigned long)GetLastError());
        return VC_SECRET_UNAVAILABLE;
    }

    unsigned char *copy = (unsigned char *)malloc((size_t)result.cbData);
    if (!copy && result.cbData > 0) {
        LocalFree(result.pbData);
        set_error(error, error_capacity, "out of memory");
        return VC_SECRET_ERROR;
    }
    if (result.cbData > 0) memcpy(copy, result.pbData, (size_t)result.cbData);
    *output = copy;
    *output_len = (size_t)result.cbData;
    LocalFree(result.pbData);
    return VC_SECRET_OK;
}

int vc_dpapi_protect(
    const unsigned char *input, size_t input_len,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity) {
    return dpapi_transform(
        input, input_len, 1, output, output_len, error, error_capacity);
}

int vc_dpapi_unprotect(
    const unsigned char *input, size_t input_len,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity) {
    return dpapi_transform(
        input, input_len, 0, output, output_len, error, error_capacity);
}

int vc_keyring_store(
    const char *name, const char *value,
    char *error, size_t error_capacity) {
    (void)name;
    (void)value;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_lookup(
    const char *name, char **value_out,
    char *error, size_t error_capacity) {
    (void)name;
    if (value_out) *value_out = NULL;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_clear(
    const char *name, char *error, size_t error_capacity) {
    (void)name;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_list(
    char ***names_out, size_t *count_out,
    char *error, size_t error_capacity) {
    if (names_out) *names_out = NULL;
    if (count_out) *count_out = 0;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

#elif defined(__linux__)

#include <dlfcn.h>
#include <pthread.h>

typedef struct {
    const char *name;
    int type;
} SecretSchemaAttribute;

typedef struct {
    const char *name;
    int flags;
    SecretSchemaAttribute attributes[32];
    int reserved;
    void *reserved1;
    void *reserved2;
    void *reserved3;
    void *reserved4;
    void *reserved5;
    void *reserved6;
    void *reserved7;
} SecretSchema;

typedef struct {
    uint32_t domain;
    int code;
    char *message;
} SecretGError;

typedef struct GList {
    void *data;
    struct GList *next;
    struct GList *prev;
} GList;

static const SecretSchema VC_SCHEMA = {
    .name = "com.vericarry.cloud-api",
    .flags = 0,
    .attributes = {{"credential", 0}},
};

typedef int (*StoreSyncFn)(
    const SecretSchema *, const char *, const char *, const char *,
    void *, SecretGError **, ...);
typedef char *(*LookupSyncFn)(
    const SecretSchema *, void *, SecretGError **, ...);
typedef int (*ClearSyncFn)(
    const SecretSchema *, void *, SecretGError **, ...);
typedef GList *(*SearchSyncFn)(
    const SecretSchema *, int, void *, SecretGError **, ...);
typedef void *(*RetrievableGetAttributesFn)(void *);
typedef void *(*HashLookupFn)(void *, const char *);
typedef void (*HashUnrefFn)(void *);
typedef void (*ListFreeFn)(GList *);
typedef void (*ObjectUnrefFn)(void *);
typedef void (*FreeFn)(void *);
typedef void (*ErrorFreeFn)(SecretGError *);
typedef void *(*RetrieveSecretSyncFn)(void *, void *, SecretGError **);
typedef const char *(*ValueGetTextFn)(void *);
typedef void (*ValueUnrefFn)(void *);

static void *libsecret_handle;
static StoreSyncFn p_store_sync;
static LookupSyncFn p_lookup_sync;
static ClearSyncFn p_clear_sync;
static SearchSyncFn p_search_sync;
static RetrievableGetAttributesFn p_get_attributes;
static HashLookupFn p_hash_lookup;
static HashUnrefFn p_hash_unref;
static ListFreeFn p_list_free;
static ObjectUnrefFn p_object_unref;
static FreeFn p_free;
static ErrorFreeFn p_error_free;
static RetrieveSecretSyncFn p_retrieve_secret_sync;
static ValueGetTextFn p_value_get_text;
static ValueUnrefFn p_value_unref;

static pthread_once_t load_once = PTHREAD_ONCE_INIT;
static int loaded = 0;

static void load_libsecret(void) {
    libsecret_handle = dlopen("libsecret-1.so.0", RTLD_LAZY | RTLD_LOCAL);
    void *glib_handle = dlopen("libglib-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    void *gobject_handle = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!libsecret_handle || !glib_handle || !gobject_handle) return;

    p_store_sync = (StoreSyncFn)dlsym(libsecret_handle, "secret_password_store_sync");
    p_lookup_sync = (LookupSyncFn)dlsym(libsecret_handle, "secret_password_lookup_sync");
    p_clear_sync = (ClearSyncFn)dlsym(libsecret_handle, "secret_password_clear_sync");
    p_search_sync = (SearchSyncFn)dlsym(libsecret_handle, "secret_password_search_sync");
    p_get_attributes = (RetrievableGetAttributesFn)dlsym(
        libsecret_handle, "secret_retrievable_get_attributes");
    p_retrieve_secret_sync = (RetrieveSecretSyncFn)dlsym(
        libsecret_handle, "secret_retrievable_retrieve_secret_sync");
    p_value_get_text = (ValueGetTextFn)dlsym(
        libsecret_handle, "secret_value_get_text");
    p_value_unref = (ValueUnrefFn)dlsym(libsecret_handle, "secret_value_unref");
    p_hash_lookup = (HashLookupFn)dlsym(glib_handle, "g_hash_table_lookup");
    p_hash_unref = (HashUnrefFn)dlsym(glib_handle, "g_hash_table_unref");
    p_list_free = (ListFreeFn)dlsym(glib_handle, "g_list_free");
    p_free = (FreeFn)dlsym(glib_handle, "g_free");
    p_error_free = (ErrorFreeFn)dlsym(glib_handle, "g_error_free");
    p_object_unref = (ObjectUnrefFn)dlsym(gobject_handle, "g_object_unref");

    loaded = p_store_sync && p_lookup_sync && p_clear_sync && p_search_sync
        && p_get_attributes && p_hash_lookup && p_hash_unref && p_list_free
        && p_free && p_error_free && p_object_unref && p_retrieve_secret_sync
        && p_value_get_text && p_value_unref;
}

static int ensure_loaded(void) {
    pthread_once(&load_once, load_libsecret);
    return loaded;
}

static int finish_error(
    SecretGError *gerror, const char *operation,
    char *error, size_t error_capacity) {
    if (gerror) {
        char detail[192];
        if (gerror->message) {
            snprintf(detail, sizeof(detail), "%s", gerror->message);
        } else {
            snprintf(detail, sizeof(detail), "error code %d", gerror->code);
        }
        if (p_error_free) p_error_free(gerror);
        if (error && error_capacity > 0) {
            snprintf(error, error_capacity, "%s: %s", operation, detail);
        }
    } else {
        set_error(error, error_capacity, operation);
    }
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_store(
    const char *name, const char *value,
    char *error, size_t error_capacity) {
    if (!name || !value) {
        set_error(error, error_capacity, "missing credential name or value");
        return VC_SECRET_UNAVAILABLE;
    }
    if (!ensure_loaded()) {
        set_error(error, error_capacity, "libsecret is not available");
        return VC_SECRET_UNAVAILABLE;
    }
    char label[160];
    snprintf(label, sizeof(label), "VeriCarry credential %.96s", name);
    SecretGError *gerror = NULL;
    int ok = p_store_sync(
        &VC_SCHEMA, NULL, label, value, NULL, &gerror,
        "credential", name, (const char *)NULL);
    if (!ok) return finish_error(gerror, "secret_password_store_sync", error, error_capacity);
    return VC_SECRET_OK;
}

int vc_keyring_lookup(
    const char *name, char **value_out,
    char *error, size_t error_capacity) {
    if (value_out) *value_out = NULL;
    if (!name || !value_out) {
        set_error(error, error_capacity, "missing credential name");
        return VC_SECRET_UNAVAILABLE;
    }
    if (!ensure_loaded()) {
        set_error(error, error_capacity, "libsecret is not available");
        return VC_SECRET_UNAVAILABLE;
    }
    SecretGError *gerror = NULL;
    char *found = p_lookup_sync(
        &VC_SCHEMA, NULL, &gerror, "credential", name, (const char *)NULL);
    if (!found) {
        if (gerror) return finish_error(gerror, "secret_password_lookup_sync", error, error_capacity);
        return VC_SECRET_NOT_FOUND;
    }
    size_t length = strlen(found);
    char *copy = (char *)malloc(length + 1);
    if (!copy) {
        p_free(found);
        set_error(error, error_capacity, "out of memory");
        return VC_SECRET_ERROR;
    }
    memcpy(copy, found, length + 1);
    p_free(found);
    *value_out = copy;
    return VC_SECRET_OK;
}

int vc_keyring_clear(
    const char *name, char *error, size_t error_capacity) {
    if (!name) {
        set_error(error, error_capacity, "missing credential name");
        return VC_SECRET_UNAVAILABLE;
    }
    if (!ensure_loaded()) {
        set_error(error, error_capacity, "libsecret is not available");
        return VC_SECRET_UNAVAILABLE;
    }
    SecretGError *gerror = NULL;
    int ok = p_clear_sync(
        &VC_SCHEMA, NULL, &gerror, "credential", name, (const char *)NULL);
    if (!ok) return finish_error(gerror, "secret_password_clear_sync", error, error_capacity);
    return VC_SECRET_OK;
}

int vc_keyring_list(
    char ***names_out, size_t *count_out,
    char *error, size_t error_capacity) {
    if (names_out) *names_out = NULL;
    if (count_out) *count_out = 0;
    if (!names_out || !count_out) {
        set_error(error, error_capacity, "missing list output");
        return VC_SECRET_UNAVAILABLE;
    }
    if (!ensure_loaded()) {
        set_error(error, error_capacity, "libsecret is not available");
        return VC_SECRET_UNAVAILABLE;
    }
    SecretGError *gerror = NULL;
    GList *items = p_search_sync(
        &VC_SCHEMA, 1 << 1, NULL, &gerror, (const char *)NULL);
    if (!items) {
        if (gerror) return finish_error(gerror, "secret_password_search_sync", error, error_capacity);
        return VC_SECRET_OK;
    }

    char **names = NULL;
    size_t count = 0;
    size_t capacity = 0;
    for (GList *node = items; node; node = node->next) {
        void *item = node->data;
        if (!item) continue;
        void *attributes = p_get_attributes(item);
        const char *credential = attributes
            ? (const char *)p_hash_lookup(attributes, "credential")
            : NULL;
        if (credential) {
            if (count == capacity) {
                size_t next = capacity ? capacity * 2 : 8;
                char **grown = (char **)realloc(names, next * sizeof(char *));
                if (!grown) break;
                names = grown;
                capacity = next;
            }
            size_t length = strlen(credential);
            char *copy = (char *)malloc(length + 1);
            if (copy) {
                memcpy(copy, credential, length + 1);
                names[count++] = copy;
            }
        }
        if (attributes) p_hash_unref(attributes);
        p_object_unref(item);
    }
    p_list_free(items);
    *names_out = names;
    *count_out = count;
    return VC_SECRET_OK;
}

#else

int vc_dpapi_protect(
    const unsigned char *input, size_t input_len,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity) {
    (void)input;
    (void)input_len;
    if (output) *output = NULL;
    if (output_len) *output_len = 0;
    set_error(error, error_capacity, "DPAPI is only available on Windows");
    return VC_SECRET_UNAVAILABLE;
}

int vc_dpapi_unprotect(
    const unsigned char *input, size_t input_len,
    unsigned char **output, size_t *output_len,
    char *error, size_t error_capacity) {
    (void)input;
    (void)input_len;
    if (output) *output = NULL;
    if (output_len) *output_len = 0;
    set_error(error, error_capacity, "DPAPI is only available on Windows");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_store(
    const char *name, const char *value,
    char *error, size_t error_capacity) {
    (void)name;
    (void)value;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_lookup(
    const char *name, char **value_out,
    char *error, size_t error_capacity) {
    (void)name;
    if (value_out) *value_out = NULL;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_clear(
    const char *name, char *error, size_t error_capacity) {
    (void)name;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

int vc_keyring_list(
    char ***names_out, size_t *count_out,
    char *error, size_t error_capacity) {
    if (names_out) *names_out = NULL;
    if (count_out) *count_out = 0;
    set_error(error, error_capacity, "libsecret is only available on Linux");
    return VC_SECRET_UNAVAILABLE;
}

#endif
