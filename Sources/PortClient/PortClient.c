#define DBB_XPC_INTERNAL
#include "PortClient.h"
#include <xpc/xpc.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <limits.h>
#include <unistd.h>

static int decode_reply(xpc_object_t response, bool wants_socket, int *descriptor) {
    *descriptor = -1;
    if (xpc_get_type(response) != XPC_TYPE_DICTIONARY) return ENOTCONN;
    xpc_object_t version = xpc_dictionary_get_value(response, "version");
    xpc_object_t error = xpc_dictionary_get_value(response, "error");
    if (!version || xpc_get_type(version) != XPC_TYPE_INT64 ||
        xpc_int64_get_value(version) != DBB_PROTOCOL_VERSION ||
        !error || xpc_get_type(error) != XPC_TYPE_INT64) return EPROTO;
    int64_t code = xpc_int64_get_value(error);
    if (code < 0 || code > INT_MAX) return EPROTO;
    if (code || !wants_socket)
        return xpc_dictionary_get_count(response) == 2 ? (int)code : EPROTO;
    if (xpc_dictionary_get_count(response) != 3) return EPROTO;
    int fd = xpc_dictionary_dup_fd(response, "socket");
    if (fd < 0) return EPROTO;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) == -1) {
        close(fd);
        return EPROTO;
    }
    *descriptor = fd;
    return 0;
}

static void send_request(xpc_object_t message, bool wants_socket, void (^completion)(int, int)) {
    dispatch_queue_t queue = dispatch_get_main_queue();
    xpc_connection_t connection = xpc_connection_create_mach_service(
        DBB_SERVICE, queue, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if (!connection) { completion(ENOTCONN, -1); return; }
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(connection);
    // Both callbacks run on the same serial queue. Keep one reference until
    // the deadline, including when launchd has disabled or removed the job.
    __block bool finished = false;
    xpc_connection_send_message_with_reply(connection, message, queue, ^(xpc_object_t response) {
        if (finished) return;
        finished = true;
        int fd;
        int error = decode_reply(response, wants_socket, &fd);
        xpc_connection_cancel(connection);
        completion(error, fd);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), queue, ^{
        if (!finished) {
            finished = true;
            xpc_connection_cancel(connection);
            completion(ETIMEDOUT, -1);
        }
        xpc_release(connection);
    });
}

void dbb_request_port(int port, void (^completion)(int, int)) {
    if (port != 0 && port != 80 && port != 443) { completion(EINVAL, -1); return; }
    xpc_object_t message = xpc_dictionary_create_empty();
    xpc_dictionary_set_int64(message, "port", port);
    send_request(message, port != 0, completion);
    xpc_release(message);
}

void dbb_request_hosts(const void *bytes, size_t length, void (^completion)(int)) {
    int error = dbb_validate_hosts(bytes, length);
    if (error) { completion(error); return; }
    // xpc_data_create copies a Swift buffer even if its lifetime ends on return.
    xpc_object_t data = xpc_data_create(bytes, length);
    xpc_object_t message = xpc_dictionary_create_empty();
    xpc_dictionary_set_value(message, "hosts", data);
    xpc_release(data);
    send_request(message, false, ^(int result, int fd) { (void)fd; completion(result); });
    xpc_release(message);
}
