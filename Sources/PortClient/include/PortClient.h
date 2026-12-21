#ifndef DBBREW_PORT_CLIENT_H
#define DBBREW_PORT_CLIENT_H
#include <stddef.h>

// The completion owns a nonnegative socket descriptor. Port zero is a status check.
void dbb_request_port(int port, void (^ _Nonnull completion)(int error, int descriptor));

// Copies LF-separated ASCII names before returning. Empty data clears the managed block.
void dbb_request_hosts(const void * _Nullable bytes, size_t length,
                       void (^ _Nonnull completion)(int error));

#ifdef DBB_XPC_INTERNAL
#include <errno.h>
#include <stdbool.h>
#include <strings.h>

#define DBB_SERVICE "com.coderyee.DBBrewServer.PortHelper"
#define DBB_PROTOCOL_VERSION 2
#define DBB_HOSTS_LIMIT 65536

// Check the same restricted wire format at both ends, before touching the hosts file.
static inline int dbb_validate_hosts(const void * _Nullable bytes, size_t length) {
    if (length > DBB_HOSTS_LIMIT) return E2BIG;
    if (length == 0) return 0;
    if (!bytes) return EINVAL;
    const unsigned char *text = bytes;
    size_t start = 0, label = 0;
    bool letter = false;
    for (size_t i = 0; i <= length; i++) {
        unsigned char ch = i < length ? text[i] : '\n';
        if (ch == '.' || ch == '\n') {
            if (!label || text[i - 1] == '-') return EINVAL;
            if (ch == '\n') {
                if (!letter || i - start > 253 ||
                    (i - start == 9 && strncasecmp((const char *)text + start, "localhost", 9) == 0))
                    return EINVAL;
                start = i + 1;
            }
            label = 0;
            letter = false;
        } else {
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) letter = true;
            else if (!(ch >= '0' && ch <= '9') && !(ch == '-' && label)) return EINVAL;
            if (++label > 63) return EINVAL;
        }
    }
    return 0;
}
#endif
#endif
