// ios-side probe for bring-up: every few seconds it writes the process list and where each thread of
// the chosen processes is (pc, lr, run state) to /var/log/brighton-diag.txt, which the host reads from
// the disk after a run. It runs as a launchd daemon and uses task_for_pid, so root and no sandbox
#include <mach/mach.h>
#include <stdio.h>
#include <arpa/inet.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/select.h>

extern int proc_pidpath(int pid, void *buffer, uint32_t size);

static void threads_of(FILE *out, pid_t pid) {
    task_t task;
    thread_act_array_t threads;
    mach_msg_type_number_t count = 0;
    kern_return_t status = task_for_pid(mach_task_self(), pid, &task);
    if (status != KERN_SUCCESS) {
        fprintf(out, "  task_for_pid %d failed %d\n", pid, status);
        return;
    }
    if (task_threads(task, &threads, &count) != KERN_SUCCESS) return;
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        arm_thread_state_t state;
        mach_msg_type_number_t stateCount = ARM_THREAD_STATE_COUNT;
        thread_basic_info_data_t info;
        mach_msg_type_number_t infoCount = THREAD_BASIC_INFO_COUNT;
        int haveState = thread_get_state(threads[i], ARM_THREAD_STATE, (thread_state_t)&state, &stateCount) == KERN_SUCCESS;
        int haveInfo = thread_info(threads[i], THREAD_BASIC_INFO, (thread_info_t)&info, &infoCount) == KERN_SUCCESS;
        fprintf(out, "  thread %u run_state %d flags %d", i, haveInfo ? info.run_state : -1, haveInfo ? info.flags : -1);
        if (haveState) fprintf(out, " pc %08x lr %08x sp %08x", state.__pc, state.__lr, state.__sp);
        fputc('\n', out);
        if (haveState && state.__sp) {
            // the words on the stack are what is left of the callers; the host resolves the ones that are code
            uint32_t words[96];
            vm_size_t got = 0;
            if (vm_read_overwrite(task, state.__sp, sizeof(words), (vm_address_t)words, &got) == KERN_SUCCESS) {
                fprintf(out, "   stack");
                for (vm_size_t w = 0; w < got / 4; ++w) fprintf(out, " %08x", words[w]);
                fputc('\n', out);
            }
        }
    }
}

// asks lockdownd the simplest question it knows, to tell a lockdownd that does not answer from a client that asks wrong
static void ask_lockdownd(FILE *out) {
    static const char request[] = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>";
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strcpy(address.sun_path, "/var/run/lockdown.sock");
    address.sun_len = sizeof(address);
    struct timeval timeout = {4, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    fcntl(fd, F_SETFL, O_NONBLOCK);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0 && errno != EINPROGRESS) { fprintf(out, "lockdownd connect errno %d\n", errno); close(fd); return; }
    fd_set writable;
    FD_ZERO(&writable);
    FD_SET(fd, &writable);
    struct timeval wait = {3, 0};
    if (select(fd + 1, NULL, &writable, NULL, &wait) <= 0) { fprintf(out, "lockdownd connect did not complete in 3 s\n"); close(fd); return; }
    fcntl(fd, F_SETFL, 0);
    uint32_t length = htonl(sizeof(request) - 1);
    send(fd, &length, 4, 0);
    send(fd, request, sizeof(request) - 1, 0);
    char reply[256];
    ssize_t got = recv(fd, reply, sizeof(reply) - 1, 0);
    if (got < 0) fprintf(out, "lockdownd recv errno %d\n", errno);
    else { reply[got] = 0; fprintf(out, "lockdownd answered %zd bytes: %s\n", got, got > 4 ? reply + 4 : ""); }
    close(fd);
}

int main(void) {
    for (;;) {
        sleep(10);
        int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
        size_t size = 0;
        if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0) continue;
        struct kinfo_proc *list = malloc(size + 4096);
        if (!list) continue;
        size += 4096;
        if (sysctl(mib, 3, list, &size, NULL, 0) != 0) { free(list); continue; }
        FILE *out = fopen("/var/log/brighton-diag.txt", "w");
        if (!out) { free(list); continue; }
        size_t n = size / sizeof(*list);
        for (size_t i = 0; i < n; ++i) {
            fprintf(out, "pid %d ppid %d stat %d %s\n", list[i].kp_proc.p_pid, list[i].kp_eproc.e_ppid, list[i].kp_proc.p_stat, list[i].kp_proc.p_comm);
            if (strcmp(list[i].kp_proc.p_comm, "brighton_diag") && list[i].kp_proc.p_pid > 1) threads_of(out, list[i].kp_proc.p_pid);
        }
        fclose(out);
        free(list);
        // the 5.1.1 kernel does not write its buffers to the disk image on its own, so a host reading the disk after a run sees nothing new
        sync();
        FILE *answer = fopen("/var/log/brighton-diag-lockdown.txt", "a");
        if (answer) { ask_lockdownd(answer); fclose(answer); }
        sync();
    }
}
