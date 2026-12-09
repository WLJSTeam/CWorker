#include "llink_ipc.h"
#include "wxfc_examples.h"
#include <bootstrap.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

static int get_mapping(mach_vm_address_t *input, mach_vm_address_t *output, uint64_t *size)
{
    mach_port_t rendezvous = MACH_PORT_NULL, reply = MACH_PORT_NULL;
    if (task_get_bootstrap_port(mach_task_self(), &rendezvous) != KERN_SUCCESS)
        return -1;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), rendezvous); return -1;
    }
    LLinkMachMessage msg = {0};
    msg.hello.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
    msg.hello.msgh_size = sizeof(mach_msg_header_t);
    msg.hello.msgh_remote_port = rendezvous;
    msg.hello.msgh_local_port = reply;
    msg.hello.msgh_id = LLINK_MAGIC;
    kern_return_t kr = mach_msg(&msg.hello, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                               msg.hello.msgh_size, 0, MACH_PORT_NULL, 5000, MACH_PORT_NULL);
    mach_port_deallocate(mach_task_self(), rendezvous);
    if (kr == KERN_SUCCESS)
        kr = mach_msg(&msg.hello, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(msg), reply, 5000, MACH_PORT_NULL);
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    if (kr != KERN_SUCCESS) return -1;
    if (!(msg.hello.msgh_bits & MACH_MSGH_BITS_COMPLEX) ||
        msg.hello.msgh_size != sizeof(LLinkMapping) || msg.hello.msgh_id != LLINK_MAGIC ||
        msg.mapping.body.msgh_descriptor_count != 3 || !msg.mapping.size) {
        mach_msg_destroy(&msg.hello); return -1;
    }
    /* Restore the normal bootstrap environment before running user work. */
    kr = task_set_bootstrap_port(mach_task_self(), msg.mapping.bootstrap.name);
    if (kr == KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), bootstrap_port);
        bootstrap_port = msg.mapping.bootstrap.name;
        msg.mapping.bootstrap.name = MACH_PORT_NULL; /* Global owns this right. */
        *input = 0;
        *output = 0;
        *size = msg.mapping.size;
        kr = mach_vm_map(mach_task_self(), input, *size, 0, VM_FLAGS_ANYWHERE,
                         msg.mapping.input.name, 0, FALSE,
                         VM_PROT_READ, VM_PROT_READ, VM_INHERIT_NONE);
        if (kr == KERN_SUCCESS) {
            kr = mach_vm_map(mach_task_self(), output, *size, 0, VM_FLAGS_ANYWHERE,
                             msg.mapping.output.name, 0, FALSE,
                             VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE,
                             VM_INHERIT_NONE);
            if (kr != KERN_SUCCESS) mach_vm_deallocate(mach_task_self(), *input, *size);
        }
    }
    mach_msg_destroy(&msg.hello);
    return kr == KERN_SUCCESS ? 0 : -1;
}

/* Demonstration callback makes nonblocking execution observable in WL. */
static WxfValue my_delay(WxfArgs *args, uint32_t argc)
{
    if (argc != 2) abort();
    int64_t ms = wxf_next_int(args);
    if (ms < 0 || ms > 60000) abort();
    struct timespec delay = {(time_t)(ms / 1000), (long)(ms % 1000) * 1000000};
    while (nanosleep(&delay, &delay) && errno == EINTR) {}
    return wxf_next(args);
}

int main(void)
{
    /* No core files for the deliberate crash demonstration. */
    struct rlimit core = {0, 0};
    (void)setrlimit(RLIMIT_CORE, &core);
    int one = 1;
    if (setsockopt(LLINK_FD, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one))) return 10;
    mach_vm_address_t input, output;
    uint64_t size;
    if (get_mapping(&input, &output, &size)) return 11;
    const volatile unsigned char *source = (const volatile unsigned char *)(uintptr_t)input;
    volatile unsigned char *destination = (volatile unsigned char *)(uintptr_t)output;
    /* Allocate once, reuse across all invocations. Checked WXF parsing confines
     * malformed input / output overflow failures to this process. */
    const size_t scratch_capacity = 64u * 1024u * 1024u;
    void *scratch = malloc(scratch_capacity);
    if (!scratch) return 14;
    WxfBinding worker_bindings[sizeof(bindings) / sizeof(bindings[0]) + 2];
    memcpy(worker_bindings, bindings, sizeof(bindings));
    worker_bindings[sizeof(bindings) / sizeof(bindings[0])] = (WxfBinding){"Global`MyDelay", my_delay};
    worker_bindings[sizeof(bindings) / sizeof(bindings[0]) + 1] = (WxfBinding){"MyDelay", my_delay};
    WxfSlot slots[16];
    wxf_dispatch_init(slots, 16, worker_bindings, sizeof(worker_bindings) / sizeof(worker_bindings[0]));
    LLinkReply reply = {.magic = LLINK_MAGIC};
    if (llink_send(LLINK_FD, &reply, sizeof(reply))) return 12;
    LLinkCommand command;
    /* Blocking read: no polling loop while idle. EOF means the host went away. */
    while (!llink_receive(LLINK_FD, &command, sizeof(command))) {
        if (command.magic != LLINK_MAGIC) return 13;
        if (command.delay_ms) {
            struct timespec delay = {(time_t)(command.delay_ms / 1000),
                                     (long)(command.delay_ms % 1000) * 1000000};
            while (nanosleep(&delay, &delay) && errno == EINTR) {}
        }
        if (command.operation == LLINK_CRASH) {
            /* Deterministic signal death, without invoking C undefined behavior. */
            raise(SIGKILL);
        }
        if (command.operation == LLINK_WRITE_INPUT)
            *(volatile unsigned char *)(uintptr_t)input = 123; /* Must fault. */
        if (command.operation == LLINK_EXIT) return (int)(command.value & 255);
        reply.result = 0;
        reply.request_id = command.request_id;
        reply.output_length = 0;
        if (command.operation == LLINK_ADD)
            for (uint64_t i = 0; i < size; ++i) destination[i] = (unsigned char)(source[i] + command.value);
        else if (command.operation == LLINK_FILL)
            for (uint64_t i = 0; i < size; ++i) destination[i] = (unsigned char)command.value;
        else if (command.operation == LLINK_WXF) {
            if (!command.value || command.value > size) reply.result = -2;
            else reply.output_length = wxf_eval((const void *)(uintptr_t)input, (size_t)command.value,
                scratch, scratch_capacity, (void *)(uintptr_t)output, (size_t)size, slots, 16);
        } else reply.result = -1;
        __sync_synchronize();
        if (llink_send(LLINK_FD, &reply, sizeof(reply))) break;
    }
    free(scratch);
    mach_vm_deallocate(mach_task_self(), input, size);
    mach_vm_deallocate(mach_task_self(), output, size);
    close(LLINK_FD);
    return 0;
}
