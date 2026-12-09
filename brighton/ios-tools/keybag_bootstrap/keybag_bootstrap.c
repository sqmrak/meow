// iOS-side first-boot helper for the reference rootfs. A restored
// device gets /private/var/keybags/systembag.kb from the restore
// ramdisk; this rootfs comes straight from the IPSW without one, and
// keybagd treats a missing system keybag as fatal ("tears in rain") and
// reboots into recovery. Installed as keybagd's launchd program: creates
// the system keybag through MobileKeyBag (the same call a restore makes)
// when there is none, then execs keybagd itself so it keeps keybagd's
// launchd job and Mach service check-in
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef BRIGHTON_EFFACEABLE
#include <mach/mach.h>
#endif

typedef int (*MKBKeyBagCreateSystemFunction)(void *passcode, const char *volume);

#ifdef BRIGHTON_EFFACEABLE
// the 5.1.1 MobileKeyBag keeps its wipe id and key material in effaceable lockers, which a restore formats
// first. The flash of this disk is blank, so without a format every locker write fails with
// "Can't store blastable bytes". Selectors of AppleEffaceableStorageUserClient: 3 isFormatted, 4 format
static void format_effaceable_storage(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!iokit) return;
    void *(*matching)(const char *) = (void *(*)(const char *))dlsym(iokit, "IOServiceMatching");
    uint32_t (*first)(uint32_t, void *) = (uint32_t (*)(uint32_t, void *))dlsym(iokit, "IOServiceGetMatchingService");
    int (*open_service)(uint32_t, uint32_t, uint32_t, uint32_t *) = (int (*)(uint32_t, uint32_t, uint32_t, uint32_t *))dlsym(iokit, "IOServiceOpen");
    int (*call)(uint32_t, uint32_t, const uint64_t *, uint32_t, uint64_t *, uint32_t *) =
        (int (*)(uint32_t, uint32_t, const uint64_t *, uint32_t, uint64_t *, uint32_t *))dlsym(iokit, "IOConnectCallScalarMethod");
    if (!matching || !first || !open_service || !call) return;
    uint32_t service = first(0, matching("AppleEffaceableStorage"));
    uint32_t connection = 0;
    if (!service || open_service(service, mach_task_self(), 0, &connection) != 0) return;
    uint64_t formatted = 0;
    uint32_t count = 1;
    int result = call(connection, 3, 0, 0, &formatted, &count);
    if (result == 0 && formatted) return;
    result = call(connection, 4, 0, 0, 0, 0);
    fprintf(stderr, "keybag_bootstrap: effaceable format -> %d\n", result);
}
#endif

int main(int argc, char **argv) {
    struct stat info;
    if (stat("/private/var/keybags/systembag.kb", &info) != 0) {
        mkdir("/private/var/keybags", 0700);
#ifdef BRIGHTON_EFFACEABLE
        format_effaceable_storage();
#endif
        void *framework = dlopen("/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag", RTLD_NOW);
        MKBKeyBagCreateSystemFunction create = framework ? (MKBKeyBagCreateSystemFunction)dlsym(framework, "MKBKeyBagCreateSystem") : 0;
        int result = create ? create(0, "/private/var") : -1000;
        fprintf(stderr, "keybag_bootstrap: MKBKeyBagCreateSystem -> %d\n", result);
    }
    if (argc > 1) execv(argv[1], argv + 1);
    return 1;
}
