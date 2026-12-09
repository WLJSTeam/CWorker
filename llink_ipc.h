#ifndef LLINK_IPC_H
#define LLINK_IPC_H
#ifndef __APPLE__
#error "This zero-copy ByteArray prototype requires macOS Mach VM."
#endif
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdint.h>
#include <sys/socket.h>
#include <unistd.h>

#define LLINK_FD 3
#define LLINK_MAGIC 0x4c4c4932u
/* One outstanding command; socket messages contain no ByteArray payload. */
typedef struct { uint32_t magic, operation; uint64_t value, delay_ms, request_id; } LLinkCommand;
typedef struct { uint32_t magic; int32_t result; uint64_t request_id, output_length; } LLinkReply;
enum { LLINK_ADD = 1, LLINK_FILL = 2, LLINK_CRASH = 3, LLINK_EXIT = 4, LLINK_WRITE_INPUT = 5, LLINK_WXF = 6 };
enum { LLINK_READY = 0, LLINK_BUSY = 1, LLINK_DONE = 2,
       LLINK_EXITED = 3, LLINK_CRASHED = 4, LLINK_STOPPED = 5 };
/* Bootstrap rendezvous transfers capabilities, never the parent's task port. */
typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t input;
    mach_msg_port_descriptor_t output;
    mach_msg_port_descriptor_t bootstrap;
    uint64_t size;
} LLinkMapping;
typedef union {
    mach_msg_header_t hello;
    LLinkMapping mapping;
    unsigned char storage[sizeof(LLinkMapping) + MAX_TRAILER_SIZE];
} LLinkMachMessage;

static inline int llink_send(int fd, const void *buf, size_t size)
{
    const char *p = buf;
    while (size) {
        ssize_t n = send(fd, p, size, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n; size -= (size_t)n;
    }
    return 0;
}
static inline int llink_receive(int fd, void *buf, size_t size)
{
    char *p = buf;
    while (size) {
        ssize_t n = read(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n; size -= (size_t)n;
    }
    return 0;
}
#endif
