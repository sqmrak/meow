/* waits for SpringBoard, then asks it to launch an application, for the ios 3 GL application test */
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

/* the pid of the process called name, 0 when there is none */
static int find_process(const char *name) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0 || size == 0) return 0;
    struct kinfo_proc *list = malloc(size);
    if (!list || sysctl(mib, 3, list, &size, NULL, 0) != 0) { free(list); return 0; }
    int pid = 0;
    for (size_t i = 0; i < size / sizeof(*list); i++) {
        if (strcmp(list[i].kp_proc.p_comm, name) == 0) { pid = list[i].kp_proc.p_pid; break; }
    }
    free(list);
    return pid;
}

int main(int argc, char **argv) {
    const char *identifier = argc > 1 ? argv[1] : "dev.brighton.glapp";
    unsigned delay = argc > 2 ? (unsigned)atoi(argv[2]) : 60;
    sleep(delay);
    /* SpringBoard starts locked and SBDontLockAfterCrash keeps it unlocked after a crash, so crash it once it runs */
    if (argc > 3 && strcmp(argv[3], "crash") == 0) {
        int pid = 0;
        for (int attempt = 0; attempt < 60 && !pid; attempt++) {
            pid = find_process("SpringBoard");
            if (!pid) sleep(1);
        }
        printf("springboard pid=%d\n", pid);
        fflush(stdout);
        if (pid) {
            sleep(4);
            printf("kill=%d\n", kill(pid, SIGSEGV));
            fflush(stdout);
            sleep(10);
        }
    }
    void *library = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    printf("library=%p\n", library);
    fflush(stdout);
    if (!library) return 1;
    int (*launch)(CFStringRef, int) = (int (*)(CFStringRef, int))dlsym(library, "SBSLaunchApplicationWithIdentifier");
    printf("launch=%p\n", launch);
    fflush(stdout);
    if (!launch) return 1;
    unsigned (*server_port)(void) = (unsigned (*)(void))dlsym(library, "SBSSpringBoardServerPort");
    printf("server port=%u\n", server_port ? server_port() : 0);
    fflush(stdout);
    CFStringRef name = CFStringCreateWithCString(NULL, identifier, kCFStringEncodingUTF8);
    for (int attempt = 0; attempt < 40; attempt++) {
        int result = launch(name, 0);
        printf("attempt %d launch=%d\n", attempt, result);
        fflush(stdout);
        if (result == 0) break;
        sleep(3);
    }
    return 0;
}
