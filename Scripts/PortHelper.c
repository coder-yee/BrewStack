// A system-domain Mach service. No file paths, commands or credentials cross XPC.
#define DBB_XPC_INTERNAL
#include "../Sources/PortClient/include/PortClient.h"
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sysexits.h>
#include <unistd.h>
#include <xpc/xpc.h>

extern int32_t dbb_sync_hosts(const void *bytes, size_t length);

static uid_t allowed_uid(const char *text) {
    if (!*text || strlen(text) > 10 || strspn(text, "0123456789") != strlen(text)) return 0;
    unsigned long value = strtoul(text, NULL, 10);
    return value >= 501 && value <= INT_MAX ? (uid_t)value : 0;
}

static SecRequirementRef app_requirement(const char *hash) {
    if (strlen(hash) != 40 || strspn(hash, "0123456789abcdef") != 40) return NULL;
    CFStringRef rule = CFStringCreateWithFormat(NULL, NULL, CFSTR("cdhash H\"%s\""), hash);
    if (!rule) return NULL;
    SecRequirementRef requirement = NULL;
    OSStatus status = SecRequirementCreateWithString(rule, kSecCSDefaultFlags, &requirement);
    CFRelease(rule);
    return status == errSecSuccess ? requirement : NULL;
}

static bool authorized(xpc_object_t message, uid_t uid, SecRequirementRef app) {
    xpc_connection_t sender = xpc_dictionary_get_remote_connection(message);
    if (!sender || xpc_connection_get_euid(sender) != uid) return false;
    // Validate this message's audit token, never a caller-supplied or recycled PID.
    SecCodeRef code = NULL;
    if (SecCodeCreateWithXPCMessage(message, kSecCSDefaultFlags, &code) != errSecSuccess) return false;
    OSStatus status = SecCodeCheckValidity(code, kSecCSDefaultFlags, app);
    CFRelease(code);
    return status == errSecSuccess;
}

static int read_port(xpc_object_t message) {
    if (xpc_dictionary_get_count(message) != 1) return -1;
    xpc_object_t field = xpc_dictionary_get_value(message, "port");
    if (!field || xpc_get_type(field) != XPC_TYPE_INT64) return -1;
    int64_t value = xpc_int64_get_value(field);
    return value == 0 || value == 80 || value == 443 ? (int)value : -1;
}

static int read_hosts(xpc_object_t message, const void **bytes, size_t *length) {
    if (xpc_dictionary_get_count(message) != 1) return EINVAL;
    xpc_object_t field = xpc_dictionary_get_value(message, "hosts");
    if (!field || xpc_get_type(field) != XPC_TYPE_DATA) return EINVAL;
    *length = xpc_data_get_length(field);
    if (*length > DBB_HOSTS_LIMIT) return E2BIG;
    *bytes = *length ? xpc_data_get_bytes_ptr(field) : NULL;
    return dbb_validate_hosts(*bytes, *length);
}

static int attach_listener(int port, xpc_object_t reply) {
    if (port == 0) return 0; // Authenticated readiness check, no port reservation.
    if (port != 80 && port != 443) return EINVAL;
    const struct sockaddr_in local = {
        .sin_len = sizeof(struct sockaddr_in), .sin_family = AF_INET,
        .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return errno;
    int result = 0, yes = 1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 ||
        fcntl(fd, F_SETFL, O_NONBLOCK) == -1 ||
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == -1 ||
        bind(fd, (const struct sockaddr *)&local, sizeof(local)) == -1 ||
        listen(fd, SOMAXCONN) == -1) {
        result = errno;
    } else {
        xpc_dictionary_set_fd(reply, "socket", fd);
        if (!xpc_dictionary_get_value(reply, "socket")) result = EIO;
    }
    close(fd); // XPC owns the transferred copy.
    return result;
}

static void respond(xpc_object_t message, uid_t uid, SecRequirementRef app) {
    if (xpc_get_type(message) != XPC_TYPE_DICTIONARY) return;
    xpc_connection_t client = xpc_dictionary_get_remote_connection(message);
    if (!client) return;
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    if (!reply) return;
    int error = EPERM;
    if (authorized(message, uid, app)) {
        if (xpc_dictionary_get_value(message, "hosts")) {
            const void *bytes = NULL;
            size_t length = 0;
            error = read_hosts(message, &bytes, &length);
            if (!error) error = dbb_sync_hosts(bytes, length);
        } else {
            error = attach_listener(read_port(message), reply);
        }
    }
    xpc_dictionary_set_int64(reply, "error", error);
    xpc_dictionary_set_int64(reply, "version", DBB_PROTOCOL_VERSION);
    xpc_connection_send_message(client, reply);
    xpc_release(reply);
}

// All callbacks share one serial queue. Idle connections cannot hold slots indefinitely.
static void accept_peer(xpc_connection_t client, uid_t uid, SecRequirementRef app) {
    static unsigned clients;
    if (clients >= 16 || xpc_connection_get_euid(client) != uid) {
        xpc_connection_cancel(client);
        return;
    }
    dispatch_queue_t queue = dispatch_get_main_queue();
    dispatch_source_t timeout = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (!timeout) { xpc_connection_cancel(client); return; }
    clients++;
    xpc_retain(client);
    dispatch_source_set_event_handler(timeout, ^{ xpc_connection_cancel(client); });
    dispatch_source_set_cancel_handler(timeout, ^{ xpc_release(client); });
    dispatch_source_set_timer(timeout, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(timeout);
    xpc_connection_set_target_queue(client, queue);
    xpc_connection_set_event_handler(client, ^(xpc_object_t event) {
        if (event == XPC_ERROR_CONNECTION_INVALID) {
            dispatch_source_cancel(timeout);
            dispatch_release(timeout);
            clients--;
        } else {
            respond(event, uid, app);
        }
    });
    xpc_connection_activate(client);
}

static int self_test(void) {
    if (allowed_uid("501") != 501 || allowed_uid("0") || allowed_uid("500") ||
        allowed_uid("-1") || allowed_uid(" 501") || allowed_uid("501x") ||
        allowed_uid("4294967297") || app_requirement("xyz") ||
        app_requirement("abcdef0123456789abcdef0123456789abcdef0X")) return EXIT_FAILURE;
    SecRequirementRef rule = app_requirement("abcdef0123456789abcdef0123456789abcdef01");
    if (!rule) return EXIT_FAILURE;
    CFRelease(rule);
    xpc_object_t request = xpc_dictionary_create_empty();
    bool ok = read_port(request) == -1;
    xpc_dictionary_set_uint64(request, "port", 80);
    ok &= read_port(request) == -1;
    const int64_t ports[] = {0, 80, 443, -1, 22, 8080, 65536 + 80, INT64_MAX};
    for (size_t i = 0; i < sizeof(ports) / sizeof(*ports); ++i) {
        xpc_dictionary_set_int64(request, "port", ports[i]);
        ok &= read_port(request) == (i < 3 ? (int)ports[i] : -1);
    }
    xpc_dictionary_set_int64(request, "port", 80);
    xpc_dictionary_set_string(request, "host", "0.0.0.0");
    ok &= read_port(request) == -1;
    xpc_release(request);

    // Exercise only the parser. Self-tests never call the real hosts writer.
    const void *bytes = NULL;
    size_t length = 0;
    request = xpc_dictionary_create_empty();
    xpc_dictionary_set_string(request, "hosts", "shop.test");
    ok &= read_hosts(request, &bytes, &length) == EINVAL;
    xpc_dictionary_set_data(request, "hosts", "", 0);
    ok &= read_hosts(request, &bytes, &length) == 0 && length == 0;
    static const char valid[] = "hello\nlocalhost.php\nshop-1.test";
    xpc_dictionary_set_data(request, "hosts", valid, sizeof(valid) - 1);
    ok &= read_hosts(request, &bytes, &length) == 0 && length == sizeof(valid) - 1 &&
          memcmp(bytes, valid, length) == 0;
    static const char *invalid[] = {"localhost", "127.0.0.1", "127.0.0.1 app.test",
        "# host", "/etc/hosts", "app.test\n", "a\n\nb", "a..b", "bad;id", "bad\xff"};
    for (size_t i = 0; i < sizeof(invalid) / sizeof(*invalid); ++i) {
        xpc_dictionary_set_data(request, "hosts", invalid[i], strlen(invalid[i]));
        ok &= read_hosts(request, &bytes, &length) == EINVAL;
    }
    static char too_big[DBB_HOSTS_LIMIT + 1];
    xpc_dictionary_set_data(request, "hosts", too_big, sizeof(too_big));
    ok &= read_hosts(request, &bytes, &length) == E2BIG;
    xpc_dictionary_set_data(request, "hosts", "a\0b", 3);
    ok &= read_hosts(request, &bytes, &length) == EINVAL;
    xpc_dictionary_set_data(request, "hosts", "", 0);
    xpc_dictionary_set_int64(request, "port", 0);
    ok &= read_port(request) == -1 && read_hosts(request, &bytes, &length) == EINVAL;
    xpc_release(request);
    return ok ? EXIT_SUCCESS : EXIT_FAILURE;
}

int main(int argc, char **argv) {
    if (argc == 2 && getuid() != 0 && geteuid() != 0 && strcmp(argv[1], "--self-test") == 0)
        return self_test();
    if (argc != 3 || getuid() != 0 || geteuid() != 0) return EX_NOPERM;
    uid_t uid = allowed_uid(argv[1]);
    if (!uid) return EX_USAGE;
    SecRequirementRef app = app_requirement(argv[2]);
    if (!app) return EX_USAGE;
    xpc_connection_t service = xpc_connection_create_mach_service(
        DBB_SERVICE, dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (!service) { CFRelease(app); return EX_UNAVAILABLE; }
    xpc_connection_set_event_handler(service, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_CONNECTION) accept_peer(event, uid, app);
        else if (event == XPC_ERROR_CONNECTION_INVALID) exit(EX_UNAVAILABLE);
    });
    xpc_connection_activate(service);
    dispatch_main();
}
