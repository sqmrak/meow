/* the apps and files of the running ios, for the android app to drive over ssh.
   apps                       json of the apps outside Apple's own, icons inside as base64
   install-ipa FILE           installs the app of an ipa as a user app, the way installd does it on a phone:
                              /var/mobile/Applications/UUID/NAME.app with its Documents, Library and tmp,
                              listed under User in the installation cache (springboard then masks its icon
                              and adds the gloss, which it never does for the system apps of /Applications)
   remove-app FOLDER          removes the user app FOLDER.app with its data, or /Applications/FOLDER.app
   put KIND FILE NAME         moves FILE to the photo, inbox or file folder of the user
   zone ID OFFSET             sets the time zone, ID is an android zone and OFFSET its utc offset in seconds
   install-deb FILE           dpkg -i
   inbox                      installs the packages in the inbox folder, run at boot
   refresh                    makes springboard read /Applications again */

#include "tzif.h"
#include "zip.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <notify.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define APPLICATIONS "/Applications"
#define USER_APPLICATIONS "/private/var/mobile/Applications"
#define INSTALLATION_CACHE "/private/var/mobile/Library/Caches/com.apple.mobile.installation.plist"
#define CACHES "/private/var/mobile/Library/Caches"
#define PHOTOS "/private/var/mobile/Media/DCIM/100APPLE"
#define INBOX "/private/var/mobile/Media/Brighton/Inbox"
#define FILES "/private/var/mobile/Media/Brighton/Files"
#define ZONE_LINK "/private/var/db/timezone/localtime"
#define ZONE_ROOT "/usr/share/zoneinfo/"
#define MOBILE 501
#define INFO_LIMIT (4u << 20)
#define ICON_LIMIT (512u << 10)
#define EXPANDED_LIMIT ((uint64_t)2 << 30)
#define RESERVE ((uint64_t)8 << 20)

extern char **environ;

static CFMutableDictionaryRef load_installation_cache(void);

static void die(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    fputs("error: ", stderr);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
    exit(1);
}

/* a file name for a folder or a file: no path parts, no leading dot, no controls */
static int plain_name(const char *name) {
    size_t length = name ? strlen(name) : 0;
    if (length == 0 || length > 128 || name[0] == '.') return 0;
    for (size_t index = 0; index < length; index++) {
        unsigned char value = (unsigned char)name[index];
        if (value < 0x20 || value == 0x7F || value == '/' || value == ':' || value == '\\') return 0;
    }
    return 1;
}

static CFDictionaryRef parse_plist(const char *bytes, size_t length) {
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)bytes, (CFIndex)length);
    if (!data) return NULL;
#ifdef BRIGHTON_IOS3
    /* ios 3 CoreFoundation predates CFPropertyListCreateWithData */
    CFPropertyListRef value = CFPropertyListCreateFromXMLData(kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL);
#else
    CFPropertyListRef value = CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL, NULL);
#endif
    CFRelease(data);
    if (value && CFGetTypeID(value) != CFDictionaryGetTypeID()) { CFRelease(value); return NULL; }
    return value;
}

static CFTypeRef entry(CFDictionaryRef dictionary, const char *key, CFTypeID type) {
    CFStringRef name = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    CFTypeRef value = name ? CFDictionaryGetValue(dictionary, name) : NULL;
    if (name) CFRelease(name);
    return value && CFGetTypeID(value) == type ? value : NULL;
}

static int text(CFDictionaryRef dictionary, const char *key, char *out, size_t capacity) {
    CFStringRef value = entry(dictionary, key, CFStringGetTypeID());
    out[0] = 0;
    return value && CFStringGetCString(value, out, (CFIndex)capacity, kCFStringEncodingUTF8) && out[0];
}

static char *read_file(const char *path, size_t limit, size_t *size) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    struct stat info;
    char *bytes = NULL;
    if (fstat(fileno(file), &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0 && (uint64_t)info.st_size <= limit && (bytes = malloc((size_t)info.st_size + 1))) {
        if (fread(bytes, 1, (size_t)info.st_size, file) == (size_t)info.st_size) { bytes[info.st_size] = 0; if (size) *size = (size_t)info.st_size; }
        else { free(bytes); bytes = NULL; }
    }
    fclose(file);
    return bytes;
}

static void json_string(FILE *out, const char *value) {
    fputc('"', out);
    for (const unsigned char *cursor = (const unsigned char *)value; *cursor; cursor++) {
        if (*cursor == '"' || *cursor == '\\') fprintf(out, "\\%c", *cursor);
        else if (*cursor < 0x20) fprintf(out, "\\u%04x", *cursor);
        else fputc(*cursor, out);
    }
    fputc('"', out);
}

static void base64(FILE *out, const uint8_t *bytes, size_t length) {
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (size_t index = 0; index < length; index += 3) {
        uint32_t group = (uint32_t)bytes[index] << 16 | (index + 1 < length ? (uint32_t)bytes[index + 1] << 8 : 0) | (index + 2 < length ? bytes[index + 2] : 0);
        fputc(alphabet[group >> 18 & 63], out);
        fputc(alphabet[group >> 12 & 63], out);
        fputc(index + 1 < length ? alphabet[group >> 6 & 63] : '=', out);
        fputc(index + 2 < length ? alphabet[group & 63] : '=', out);
    }
}

/* width from the IHDR chunk, which follows the CgBI chunk in ios own png files */
static int png_width(const uint8_t *bytes, size_t length) {
    static const uint8_t signature[8] = {0x89, 'P', 'N', 'G', 13, 10, 26, 10};
    if (length < 33 || memcmp(bytes, signature, 8) != 0) return 0;
    size_t offset = 8;
    for (int chunk = 0; chunk < 2; chunk++) {
        if (offset + 12 > length) return 0;
        uint32_t size = (uint32_t)bytes[offset] << 24 | (uint32_t)bytes[offset + 1] << 16 | (uint32_t)bytes[offset + 2] << 8 | bytes[offset + 3];
        if (memcmp(bytes + offset + 4, "IHDR", 4) == 0) {
            if (size != 13 || offset + 16 > length) return 0;
            uint32_t width = (uint32_t)bytes[offset + 8] << 24 | (uint32_t)bytes[offset + 9] << 16 | (uint32_t)bytes[offset + 10] << 8 | bytes[offset + 11];
            return width > 0 && width <= 4096 ? (int)width : 0;
        }
        if (size >= 64) return 0;
        offset += 12 + size;
    }
    return 0;
}

/* the icon that fits a list row: the largest up to 256 pixels, else the smallest */
static uint8_t *choose_icon(const char *bundle, CFDictionaryRef info, size_t *size) {
    char names[24][128];
    int count = 0;
    CFArrayRef files = entry(info, "CFBundleIconFiles", CFArrayGetTypeID());
    CFDictionaryRef icons = entry(info, "CFBundleIcons", CFDictionaryGetTypeID());
    CFDictionaryRef primary = icons ? entry(icons, "CFBundlePrimaryIcon", CFDictionaryGetTypeID()) : NULL;
    CFArrayRef lists[2] = {files, primary ? entry(primary, "CFBundleIconFiles", CFArrayGetTypeID()) : NULL};
    for (int list = 0; list < 2; list++) {
        for (CFIndex index = 0; lists[list] && index < CFArrayGetCount(lists[list]) && count < 20; index++) {
            CFStringRef item = CFArrayGetValueAtIndex(lists[list], index);
            if (CFGetTypeID(item) == CFStringGetTypeID() && CFStringGetCString(item, names[count], sizeof names[count], kCFStringEncodingUTF8)) count++;
        }
    }
    CFStringRef single = entry(info, "CFBundleIconFile", CFStringGetTypeID());
    if (single && count < 22 && CFStringGetCString(single, names[count], sizeof names[count], kCFStringEncodingUTF8)) count++;
    strcpy(names[count++], "Icon.png");
    strcpy(names[count++], "Icon@2x.png");
    uint8_t *best = NULL;
    size_t best_size = 0;
    int best_width = 0;
    for (int index = 0; index < count; index++) {
        if (strchr(names[index], '/') || !names[index][0]) continue;
        char base[128];
        snprintf(base, sizeof base, "%s", names[index]);
        size_t length = strlen(base);
        if (length > 4 && strcmp(base + length - 4, ".png") == 0) base[length - 4] = 0;
        for (int variant = 0; variant < 2; variant++) {
            char path[512];
            snprintf(path, sizeof path, "%s/%s%s.png", bundle, base, variant ? "@2x" : "");
            size_t got = 0;
            uint8_t *bytes = (uint8_t *)read_file(path, ICON_LIMIT, &got);
            int width = bytes ? png_width(bytes, got) : 0;
            int better = width && (!best || (width <= 256 && (best_width > 256 || width > best_width)) || (best_width > 256 && width < best_width));
            if (better) { free(best); best = bytes; best_size = got; best_width = width; }
            else free(bytes);
        }
    }
    *size = best_size;
    return best;
}

static int protected_identifier(const char *identifier) { return strcmp(identifier, "com.saurik.Cydia") == 0; }

static CFDictionaryRef bundle_info(const char *folder) {
    char path[512];
    snprintf(path, sizeof path, APPLICATIONS "/%s/Info.plist", folder);
    size_t size = 0;
    char *bytes = read_file(path, INFO_LIMIT, &size);
    CFDictionaryRef info = bytes ? parse_plist(bytes, size) : NULL;
    free(bytes);
    return info;
}

static uint64_t free_bytes(void) {
    struct statfs info;
    return statfs(APPLICATIONS, &info) == 0 ? (uint64_t)info.f_bavail * info.f_bsize : 0;
}

static int has_suffix(const char *name, const char *suffix) {
    size_t length = strlen(name), tail = strlen(suffix);
    return length > tail && strcmp(name + length - tail, suffix) == 0;
}

static void print_app(const char *folder, const char *bundle, CFDictionaryRef info, int *first) {
    char identifier[256], name[256], version[128];
    if (!text(info, "CFBundleIdentifier", identifier, sizeof identifier) || strncmp(identifier, "com.apple.", 10) == 0) return;
    if (!text(info, "CFBundleDisplayName", name, sizeof name) && !text(info, "CFBundleName", name, sizeof name)) snprintf(name, sizeof name, "%s", folder);
    if (!text(info, "CFBundleShortVersionString", version, sizeof version)) text(info, "CFBundleVersion", version, sizeof version);
    size_t icon_size = 0;
    uint8_t *icon = choose_icon(bundle, info, &icon_size);
    if (!*first) fputc(',', stdout);
    *first = 0;
    printf("{\"folder\":"); json_string(stdout, folder);
    printf(",\"name\":"); json_string(stdout, name);
    printf(",\"id\":"); json_string(stdout, identifier);
    printf(",\"version\":"); json_string(stdout, version);
    printf(",\"protected\":%s", protected_identifier(identifier) ? "true" : "false");
    if (icon) { printf(",\"icon\":\""); base64(stdout, icon, icon_size); printf("\""); }
    printf("}");
    free(icon);
}

static void list_apps(void) {
    DIR *directory = opendir(APPLICATIONS);
    if (!directory) die("cannot read " APPLICATIONS ": %s", strerror(errno));
    printf("{\"apps\":[");
    int first = 1;
    for (struct dirent *item; (item = readdir(directory));) {
        if (!has_suffix(item->d_name, ".app") || !plain_name(item->d_name)) continue;
        CFDictionaryRef info = bundle_info(item->d_name);
        if (!info) continue;
        char folder[256], bundle[512];
        snprintf(folder, sizeof folder, "%s", item->d_name);
        folder[strlen(folder) - 4] = 0;
        snprintf(bundle, sizeof bundle, APPLICATIONS "/%s", item->d_name);
        print_app(folder, bundle, info, &first);
        CFRelease(info);
    }
    closedir(directory);
    /* the user apps, each in its container */
    CFMutableDictionaryRef cache = load_installation_cache();
    CFDictionaryRef user = cache ? CFDictionaryGetValue(cache, CFSTR("User")) : NULL;
    if (user && CFGetTypeID(user) == CFDictionaryGetTypeID()) {
        CFIndex count = CFDictionaryGetCount(user);
        const void **values = calloc((size_t)count + 1, sizeof *values);
        CFDictionaryGetKeysAndValues(user, NULL, values);
        for (CFIndex index = 0; index < count; index++) {
            if (CFGetTypeID(values[index]) != CFDictionaryGetTypeID()) continue;
            char path[1024], plist_path[1100];
            if (!text(values[index], "Path", path, sizeof path) || !has_suffix(path, ".app")) continue;
            const char *slash = strrchr(path, '/');
            char folder[256];
            snprintf(folder, sizeof folder, "%s", slash ? slash + 1 : path);
            folder[strlen(folder) - 4] = 0;
            snprintf(plist_path, sizeof plist_path, "%s/Info.plist", path);
            size_t size = 0;
            char *bytes = read_file(plist_path, INFO_LIMIT, &size);
            CFDictionaryRef info = bytes ? parse_plist(bytes, size) : NULL;
            free(bytes);
            if (!info) continue;
            print_app(folder, path, info, &first);
            CFRelease(info);
        }
        free(values);
    }
    if (cache) CFRelease(cache);
    printf("],\"free\":%llu}\n", (unsigned long long)free_bytes());
}

static void remove_tree(const char *path) {
    struct stat info;
    if (lstat(path, &info) != 0) return;
    if (S_ISDIR(info.st_mode)) {
        DIR *directory = opendir(path);
        if (directory) {
            for (struct dirent *item; (item = readdir(directory));) {
                if (strcmp(item->d_name, ".") == 0 || strcmp(item->d_name, "..") == 0) continue;
                char child[1536];
                if (snprintf(child, sizeof child, "%s/%s", path, item->d_name) < (int)sizeof child) remove_tree(child);
            }
            closedir(directory);
        }
        rmdir(path);
    } else unlink(path);
}

/* uicache handles both the ios 5 installation map and newer LaunchServices databases */
static void refresh(void) {
    if (access("/usr/bin/uicache", X_OK) != 0) die("application registration needs uikittools from Cydia");
    pid_t child = fork();
    if (child < 0) die("cannot start uicache: %s", strerror(errno));
    if (child == 0) {
        gid_t groups[] = {MOBILE};
        if (setgroups(1, groups) != 0 || setgid(MOBILE) != 0 || setuid(MOBILE) != 0 ||
            setenv("HOME", "/var/mobile", 1) != 0) _exit(126);
        char *arguments[] = {"/usr/bin/uicache", NULL};
        execve(arguments[0], arguments, environ);
        _exit(127);
    }
    int status = 0;
    pid_t waited;
    do { waited = waitpid(child, &status, 0); } while (waited < 0 && errno == EINTR);
    if (waited < 0) die("cannot wait for uicache: %s", strerror(errno));
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) die("uicache failed: %d", status);
}

/* the installation cache springboard lists apps from: System for /Applications, User for installed apps */
static CFMutableDictionaryRef load_installation_cache(void) {
    size_t size = 0;
    char *bytes = read_file(INSTALLATION_CACHE, 64u << 20, &size);
    CFMutableDictionaryRef cache = NULL;
    if (bytes) {
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)bytes, (CFIndex)size);
        if (data) {
#ifdef BRIGHTON_IOS3
            CFPropertyListRef value = CFPropertyListCreateFromXMLData(kCFAllocatorDefault, data, kCFPropertyListMutableContainersAndLeaves, NULL);
#else
            CFPropertyListRef value = CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListMutableContainersAndLeaves, NULL, NULL);
#endif
            CFRelease(data);
            if (value && CFGetTypeID(value) == CFDictionaryGetTypeID()) cache = (CFMutableDictionaryRef)value;
            else if (value) CFRelease(value);
        }
        free(bytes);
    }
    return cache;
}

static int save_installation_cache(CFDictionaryRef cache) {
#ifdef BRIGHTON_IOS3
    CFDataRef data = CFPropertyListCreateXMLData(kCFAllocatorDefault, cache);
#else
    CFDataRef data = CFPropertyListCreateData(kCFAllocatorDefault, cache, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
#endif
    if (!data) return -1;
    char staging[600];
    snprintf(staging, sizeof staging, "%s.brighton-%d", INSTALLATION_CACHE, (int)getpid());
    int descriptor = open(staging, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int ok = descriptor >= 0 && write(descriptor, CFDataGetBytePtr(data), (size_t)CFDataGetLength(data)) == CFDataGetLength(data);
    if (descriptor >= 0) { fchown(descriptor, MOBILE, MOBILE); if (fsync(descriptor) || close(descriptor)) ok = 0; }
    CFRelease(data);
    if (!ok || rename(staging, INSTALLATION_CACHE) != 0) { unlink(staging); return -1; }
    return 0;
}

static CFMutableDictionaryRef cache_section(CFMutableDictionaryRef cache, CFStringRef name) {
    CFMutableDictionaryRef section = (CFMutableDictionaryRef)CFDictionaryGetValue(cache, name);
    if (section && CFGetTypeID(section) == CFDictionaryGetTypeID()) return section;
    section = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(cache, name, section);
    CFRelease(section);
    return section;
}

/* the container of an installed user app, found by its identifier or by the name of its .app folder */
static int find_user_app(CFDictionaryRef cache, const char *identifier, const char *folder, char *container, size_t container_size,
                         char *bundle, size_t bundle_size, char *found_identifier, size_t identifier_size) {
    CFDictionaryRef user = cache ? CFDictionaryGetValue(cache, CFSTR("User")) : NULL;
    if (!user || CFGetTypeID(user) != CFDictionaryGetTypeID()) return 0;
    CFIndex count = CFDictionaryGetCount(user);
    const void **keys = calloc((size_t)count + 1, sizeof *keys), **values = calloc((size_t)count + 1, sizeof *values);
    CFDictionaryGetKeysAndValues(user, keys, values);
    int found = 0;
    for (CFIndex index = 0; index < count && !found; index++) {
        if (CFGetTypeID(keys[index]) != CFStringGetTypeID() || CFGetTypeID(values[index]) != CFDictionaryGetTypeID()) continue;
        char key[256], path[1024], home[512];
        if (!CFStringGetCString(keys[index], key, sizeof key, kCFStringEncodingUTF8)) continue;
        if (!text(values[index], "Path", path, sizeof path) || !text(values[index], "Container", home, sizeof home)) continue;
        const char *slash = strrchr(path, '/');
        const char *name = slash ? slash + 1 : path;
        size_t length = strlen(name);
        int matches = identifier ? strcmp(key, identifier) == 0
                                 : (length == strlen(folder) + 4 && strncmp(name, folder, strlen(folder)) == 0 && strcmp(name + length - 4, ".app") == 0);
        /* installd writes /private/var/mobile/Applications/UUID, older tools /var/mobile/Applications/UUID */
        int ours = strncmp(home, USER_APPLICATIONS "/", strlen(USER_APPLICATIONS) + 1) == 0 ||
                   strncmp(home, "/var/mobile/Applications/", 25) == 0;
        if (!matches || !ours || strstr(home, "/..")) continue;
        snprintf(container, container_size, "%s", home);
        snprintf(bundle, bundle_size, "%s", path);
        if (found_identifier) snprintf(found_identifier, identifier_size, "%s", key);
        found = 1;
    }
    free(keys);
    free(values);
    return found;
}

/* everything of an installed app belongs to mobile, as installd leaves it */
static void give_to_mobile(const char *path) {
    struct stat info;
    if (lstat(path, &info) != 0) return;
    lchown(path, MOBILE, MOBILE);
    if (!S_ISDIR(info.st_mode)) return;
    DIR *directory = opendir(path);
    if (!directory) return;
    for (struct dirent *item; (item = readdir(directory));) {
        if (strcmp(item->d_name, ".") == 0 || strcmp(item->d_name, "..") == 0) continue;
        char child[1536];
        if (snprintf(child, sizeof child, "%s/%s", path, item->d_name) < (int)sizeof child) give_to_mobile(child);
    }
    closedir(directory);
}

/* what installd writes for a user app: the bundle's Info.plist and where the app and its data live */
static int register_user_app(const char *identifier, const char *container, const char *bundle, CFDictionaryRef info) {
    CFMutableDictionaryRef cache = load_installation_cache();
    if (!cache) return -1;
    CFMutableDictionaryRef user = cache_section(cache, CFSTR("User"));
    CFMutableDictionaryRef record = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, info);
    CFStringRef home = CFStringCreateWithCString(kCFAllocatorDefault, container, kCFStringEncodingUTF8);
    CFStringRef path = CFStringCreateWithCString(kCFAllocatorDefault, bundle, kCFStringEncodingUTF8);
    CFStringRef temporary = CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%@/tmp/"), home);
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, identifier, kCFStringEncodingUTF8);
    CFMutableDictionaryRef environment = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(environment, CFSTR("CFFIXED_USER_HOME"), home);
    CFDictionarySetValue(environment, CFSTR("HOME"), home);
    CFDictionarySetValue(environment, CFSTR("TMPDIR"), temporary);
    CFDictionarySetValue(record, CFSTR("ApplicationType"), CFSTR("User"));
    CFDictionarySetValue(record, CFSTR("Path"), path);
    CFDictionarySetValue(record, CFSTR("Container"), home);
    CFDictionarySetValue(record, CFSTR("EnvironmentVariables"), environment);
    CFDictionarySetValue(record, CFSTR("IsContainerized"), kCFBooleanTrue);
    CFDictionarySetValue(user, key, record);
    CFMutableDictionaryRef system = (CFMutableDictionaryRef)CFDictionaryGetValue(cache, CFSTR("System"));
    if (system && CFGetTypeID(system) == CFDictionaryGetTypeID()) CFDictionaryRemoveValue(system, key);
    int result = save_installation_cache(cache);
    CFRelease(environment); CFRelease(key); CFRelease(temporary); CFRelease(path); CFRelease(home); CFRelease(record); CFRelease(cache);
    return result;
}

static int unregister_user_app(const char *identifier) {
    CFMutableDictionaryRef cache = load_installation_cache();
    if (!cache) return -1;
    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, identifier, kCFStringEncodingUTF8);
    CFMutableDictionaryRef user = (CFMutableDictionaryRef)CFDictionaryGetValue(cache, CFSTR("User"));
    if (user && CFGetTypeID(user) == CFDictionaryGetTypeID()) CFDictionaryRemoveValue(user, key);
    int result = save_installation_cache(cache);
    CFRelease(key); CFRelease(cache);
    return result;
}

/* a container name the way installd makes them: a fresh uuid */
static void new_container(char *out, size_t size) {
    CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
    CFStringRef text_uuid = CFUUIDCreateString(kCFAllocatorDefault, uuid);
    char value[64] = "";
    CFStringGetCString(text_uuid, value, sizeof value, kCFStringEncodingUTF8);
    CFRelease(text_uuid); CFRelease(uuid);
    snprintf(out, size, USER_APPLICATIONS "/%s", value);
}

static int make_parents(const char *path, mode_t mode) {
    char copy[1536];
    snprintf(copy, sizeof copy, "%s", path);
    for (char *cursor = copy + 1; *cursor; cursor++) {
        if (*cursor != '/') continue;
        *cursor = 0;
        if (mkdir(copy, mode) != 0 && errno != EEXIST) return -1;
        *cursor = '/';
    }
    return 0;
}

/* a link inside the bundle: relative, no part that climbs out */
static int safe_link(const char *target) {
    if (!target[0] || target[0] == '/' || strlen(target) > 1000) return 0;
    for (const char *part = target; *part;) {
        const char *end = strchr(part, '/');
        size_t size = end ? (size_t)(end - part) : strlen(part);
        if (size == 2 && part[0] == '.' && part[1] == '.') return 0;
        part += size + (end ? 1 : 0);
    }
    return 1;
}

static void install_ipa(const char *path) {
    zip_archive archive;
    if (zip_open(&archive, path) != 0) die("%s is not a usable ipa archive", path);
    char folder[256] = "";
    uint64_t total = 0;
    for (size_t index = 0; index < archive.count; index++) {
        const zip_entry *item = &archive.entries[index];
        if (!zip_safe_path(item->name)) die("the ipa has an unsafe path: %s", item->name);
        if (strncmp(item->name, "Payload/", 8) != 0) continue;
        const char *rest = item->name + 8;
        const char *slash = strchr(rest, '/');
        size_t size = slash ? (size_t)(slash - rest) : strlen(rest);
        if (size < 5 || size > 132 || strncmp(rest + size - 4, ".app", 4) != 0) {
            if (!(item->directory && !slash)) die("the ipa holds something besides one app in Payload");
            continue;
        }
        char name[256];
        snprintf(name, sizeof name, "%.*s", (int)(size - 4), rest);
        if (!plain_name(name)) die("the app folder name %s is not usable", name);
        if (!folder[0]) snprintf(folder, sizeof folder, "%s", name);
        else if (strcmp(folder, name) != 0) die("the ipa holds more than one app");
        total += item->size;
        if (total > EXPANDED_LIMIT) die("the app is larger than 2 GiB");
    }
    if (!folder[0]) die("the ipa has no app in Payload");
    char info_name[512];
    snprintf(info_name, sizeof info_name, "Payload/%s.app/Info.plist", folder);
    const zip_entry *info_entry = NULL;
    for (size_t index = 0; index < archive.count; index++) if (strcmp(archive.entries[index].name, info_name) == 0) info_entry = &archive.entries[index];
    size_t info_size = 0;
    char *info_bytes = info_entry && !info_entry->directory ? zip_read(&archive, info_entry, INFO_LIMIT, &info_size) : NULL;
    CFDictionaryRef info = info_bytes ? parse_plist(info_bytes, info_size) : NULL;
    free(info_bytes);
    char identifier[256], executable[256];
    if (!info || !text(info, "CFBundleIdentifier", identifier, sizeof identifier) || !text(info, "CFBundleExecutable", executable, sizeof executable)) die("the app has no usable Info.plist");
    if (strncmp(identifier, "com.apple.", 10) == 0) die("apps with the identifier of Apple's own cannot be installed");
    /* an app of the same identifier in /Applications was installed the old way: the caller removes it first */
    DIR *directory = opendir(APPLICATIONS);
    if (directory) {
        for (struct dirent *item; (item = readdir(directory));) {
            if (!has_suffix(item->d_name, ".app")) continue;
            CFDictionaryRef other = bundle_info(item->d_name);
            char existing[256];
            if (other && text(other, "CFBundleIdentifier", existing, sizeof existing) && strcmp(existing, identifier) == 0) die("%s is already installed as %s", identifier, item->d_name);
            if (other) CFRelease(other);
        }
        closedir(directory);
    }
    struct statfs space;
    if (statfs("/private/var", &space) == 0 && total + RESERVE > (uint64_t)space.f_bavail * space.f_bsize) die("the app does not fit on the disk");
    /* a new version goes into the container of the old one, so the app keeps its data, as on a phone */
    char container[512], old_bundle[1024] = "";
    CFMutableDictionaryRef cache = load_installation_cache();
    int update = find_user_app(cache, identifier, NULL, container, sizeof container, old_bundle, sizeof old_bundle, NULL, 0);
    if (cache) CFRelease(cache);
    if (!update) {
        mkdir(USER_APPLICATIONS, 0755);
        chown(USER_APPLICATIONS, MOBILE, MOBILE);
        new_container(container, sizeof container);
        if (mkdir(container, 0755) != 0) die("cannot create %s: %s", container, strerror(errno));
        const char *parts[] = {"Documents", "Library", "Library/Preferences", "Library/Caches", "tmp"};
        for (size_t part = 0; part < sizeof parts / sizeof *parts; part++) {
            char folder_path[700];
            snprintf(folder_path, sizeof folder_path, "%s/%s", container, parts[part]);
            mkdir(folder_path, 0755);
        }
    }
    char destination[1024], staging[700];
    snprintf(destination, sizeof destination, "%s/%s.app", container, folder);
    snprintf(staging, sizeof staging, "%s/.brighton-install-%d", container, (int)getpid());
    remove_tree(staging);
    if (mkdir(staging, 0755) != 0) die("cannot create %s: %s", staging, strerror(errno));
    char prefix[512];
    snprintf(prefix, sizeof prefix, "Payload/%s.app", folder);
    size_t prefix_size = strlen(prefix);
    mode_t previous = umask(0);
    for (size_t index = 0; index < archive.count; index++) {
        const zip_entry *item = &archive.entries[index];
        if (strncmp(item->name, prefix, prefix_size) != 0 || (item->name[prefix_size] != '/' && item->name[prefix_size] != 0)) continue;
        char target[1536];
        int length = snprintf(target, sizeof target, "%s/%s.app%s", staging, folder, item->name + prefix_size);
        if (length <= 0 || length >= (int)sizeof target) { remove_tree(staging); die("a path in the ipa is too long"); }
        if (item->directory || item->name[prefix_size] == 0) {
            if (make_parents(target, 0755) != 0 || (mkdir(target, 0755) != 0 && errno != EEXIST)) { remove_tree(staging); die("cannot create %s", target); }
            continue;
        }
        if (make_parents(target, 0755) != 0) { remove_tree(staging); die("cannot create the folder of %s", target); }
        if ((item->mode & 0170000) == 0120000) {
            size_t got = 0;
            char *bytes = item->size < 1024 ? zip_read(&archive, item, 1023, &got) : NULL;
            if (!bytes || !safe_link(bytes) || symlink(bytes, target) != 0) { free(bytes); remove_tree(staging); die("unusable link %s", item->name); }
            free(bytes);
            continue;
        }
        mode_t mode = item->mode & 0777 ? (item->mode & 0755) | 0600 : 0644;
        if (strcmp(item->name + prefix_size + 1, executable) == 0) mode |= 0755;
        int descriptor = open(target, O_WRONLY | O_CREAT | O_EXCL, mode);
        if (descriptor < 0 || zip_extract(&archive, item, descriptor, EXPANDED_LIMIT) != 0 || fchmod(descriptor, mode) != 0 || close(descriptor) != 0) {
            remove_tree(staging);
            die("cannot write %s", item->name);
        }
    }
    umask(previous);
    zip_close(&archive);
    char bundle[1536];
    snprintf(bundle, sizeof bundle, "%s/%s.app", staging, folder);
    char binary[1700];
    snprintf(binary, sizeof binary, "%s/%s", bundle, executable);
    if (access(binary, X_OK) != 0) { remove_tree(staging); die("the app has no executable %s", executable); }
    if (update && old_bundle[0]) remove_tree(old_bundle);
    remove_tree(destination);
    if (rename(bundle, destination) != 0) { remove_tree(staging); die("cannot move the app into %s: %s", container, strerror(errno)); }
    rmdir(staging);
    give_to_mobile(container);
    if (register_user_app(identifier, container, destination, info) != 0) die("cannot write the installation cache");
    CFRelease(info);
    refresh();
    printf("installed %s\n", folder);
}

static void remove_app(const char *folder) {
    if (!plain_name(folder)) die("%s is not an app folder", folder);
    char container[512], bundle_path[1024], identifier[256];
    CFMutableDictionaryRef cache = load_installation_cache();
    int user = find_user_app(cache, NULL, folder, container, sizeof container, bundle_path, sizeof bundle_path, identifier, sizeof identifier);
    if (cache) CFRelease(cache);
    if (user) {
        if (protected_identifier(identifier)) die("%s cannot be removed", folder);
        remove_tree(container);
        if (unregister_user_app(identifier) != 0) die("cannot write the installation cache");
        refresh();
        printf("removed %s\n", folder);
        return;
    }
    char name[512];
    snprintf(name, sizeof name, "%s.app", folder);
    CFDictionaryRef info = bundle_info(name);
    if (!info || !text(info, "CFBundleIdentifier", identifier, sizeof identifier)) die("no app %s", folder);
    CFRelease(info);
    if (strncmp(identifier, "com.apple.", 10) == 0 || protected_identifier(identifier)) die("%s cannot be removed", folder);
    char path[512];
    snprintf(path, sizeof path, APPLICATIONS "/%s", name);
    remove_tree(path);
    refresh();
    printf("removed %s\n", folder);
}

/* creates a folder below the user's media folder, every new part owned by mobile */
static void make_user_folder(const char *path) {
    char copy[1536];
    snprintf(copy, sizeof copy, "%s", path);
    for (char *cursor = copy + 1;; cursor++) {
        if (*cursor != '/' && *cursor != 0) continue;
        char saved = *cursor;
        *cursor = 0;
        if (strncmp(copy, "/private/var/mobile/", 20) == 0) {
            if (mkdir(copy, 0755) == 0) chown(copy, MOBILE, MOBILE);
            else if (errno != EEXIST) die("cannot create %s: %s", copy, strerror(errno));
        }
        *cursor = saved;
        if (saved == 0) break;
    }
}

static int copy_file(const char *source, const char *target) {
    int input = open(source, O_RDONLY);
    if (input < 0) return -1;
    char temporary[1600];
    snprintf(temporary, sizeof temporary, "%s.part", target);
    int output = open(temporary, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int result = output < 0 ? -1 : 0;
    char buffer[65536];
    while (result == 0) {
        ssize_t got = read(input, buffer, sizeof buffer);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) { result = got < 0 ? -1 : 1; break; }
        for (ssize_t done = 0; done < got;) {
            ssize_t wrote = write(output, buffer + done, (size_t)(got - done));
            if (wrote < 0 && errno == EINTR) continue;
            if (wrote <= 0) { result = -1; break; }
            done += wrote;
        }
    }
    close(input);
    if (output >= 0) {
        if (result == 1 && (fsync(output) != 0 || fchown(output, MOBILE, MOBILE) != 0)) result = -1;
        close(output);
    }
    if (result == 1 && rename(temporary, target) == 0) return 0;
    unlink(temporary);
    return -1;
}

static void put(const char *kind, const char *source, const char *requested) {
    const char *folder = strcmp(kind, "photo") == 0 ? PHOTOS : strcmp(kind, "inbox") == 0 ? INBOX : strcmp(kind, "file") == 0 ? FILES : NULL;
    if (!folder) die("unknown kind %s", kind);
    if (!plain_name(requested)) die("%s is not a usable file name", requested);
    make_user_folder(folder);
    char name[256];
    snprintf(name, sizeof name, "%s", requested);
    if (strcmp(kind, "photo") == 0) {
        const char *dot = strrchr(requested, '.');
        char extension[16] = "";
        if (!dot || strlen(dot + 1) == 0 || strlen(dot + 1) > 5) die("a photo needs an extension");
        for (size_t index = 0; dot[1 + index]; index++) {
            char value = dot[1 + index];
            if (value >= 'a' && value <= 'z') value = (char)(value - 32);
            if (!((value >= 'A' && value <= 'Z') || (value >= '0' && value <= '9'))) die("a photo needs a plain extension");
            extension[index] = value;
        }
        for (int number = 1; number <= 9999; number++) {
            int taken = 0;
            DIR *directory = opendir(PHOTOS);
            for (struct dirent *item; directory && (item = readdir(directory));) {
                char probe[16];
                snprintf(probe, sizeof probe, "IMG_%04d", number);
                if (strncasecmp(item->d_name, probe, 8) == 0) taken = 1;
            }
            if (directory) closedir(directory);
            if (!taken) { snprintf(name, sizeof name, "IMG_%04d.%s", number, extension); break; }
            if (number == 9999) die("the photo folder is full");
        }
    }
    char target[1536];
    snprintf(target, sizeof target, "%s/%s", folder, name);
    if (copy_file(source, target) != 0) die("cannot copy %s to %s: %s", source, target, strerror(errno));
    unlink(source);
    printf("added %s\n", target);
}

/* the offset the ios own zone file gives now, -1 in the second result when it cannot be read */
static int ios_offset(const char *zone, int32_t *offset) {
    char path[512];
    snprintf(path, sizeof path, ZONE_ROOT "%s", zone);
    size_t size = 0;
    char *bytes = read_file(path, 1 << 20, &size);
    int result = bytes ? tzif_offset((const uint8_t *)bytes, size, (int64_t)time(NULL), offset) : -1;
    free(bytes);
    return result;
}

static int zone_exists(const char *zone) {
    char path[512];
    snprintf(path, sizeof path, ZONE_ROOT "%s", zone);
    struct stat info;
    return stat(path, &info) == 0 && S_ISREG(info.st_mode);
}

static void set_zone(const char *id, long offset) {
    size_t length = strlen(id);
    if (length == 0 || length > 64 || id[0] == '/' || id[0] == '-' || strstr(id, "..") || strstr(id, "//")) die("%s is not a time zone", id);
    for (size_t index = 0; index < length; index++) {
        char value = id[index];
        if (!((value >= 'a' && value <= 'z') || (value >= 'A' && value <= 'Z') || (value >= '0' && value <= '9') || strchr("+-/:_", value))) die("%s is not a time zone", id);
    }
    char candidates[3][96], chosen[96] = "";
    snprintf(candidates[0], sizeof candidates[0], "%s", id);
    snprintf(candidates[1], sizeof candidates[1], "Etc/%s", id);
    candidates[2][0] = 0;
    for (int index = 0; index < 2 && !chosen[0]; index++) if (zone_exists(candidates[index])) snprintf(chosen, sizeof chosen, "%s", candidates[index]);
    if (!chosen[0]) die("time zone %s is not in the ios", id);
    /* the firmware's zone data is from 2013: when its rules disagree with the device, a fixed zone of the device's offset wins */
    int32_t ios = 0;
    if (offset % 3600 == 0 && offset >= -12 * 3600 && offset <= 14 * 3600 && ios_offset(chosen, &ios) == 0 && ios != offset) {
        int hours = (int)(offset / 3600);
        char fixed[32];
        if (hours == 0) snprintf(fixed, sizeof fixed, "Etc/GMT");
        else snprintf(fixed, sizeof fixed, "Etc/GMT%c%d", hours > 0 ? '-' : '+', hours > 0 ? hours : -hours);
        if (zone_exists(fixed)) snprintf(chosen, sizeof chosen, "%s", fixed);
    }
    char target[160], temporary[160];
    snprintf(target, sizeof target, ZONE_ROOT "%s", chosen);
    snprintf(temporary, sizeof temporary, ZONE_LINK ".%d", (int)getpid());
    unlink(temporary);
    if (symlink(target, temporary) != 0 || rename(temporary, ZONE_LINK) != 0) die("cannot link the time zone: %s", strerror(errno));
    notify_post("com.apple.system.timezone");
    printf("zone %s\n", chosen);
}

static int run_dpkg(const char *file) {
    char *arguments[] = {"/usr/bin/dpkg", "-i", (char *)file, NULL};
    pid_t child;
    if (posix_spawn(&child, arguments[0], NULL, NULL, arguments, environ) != 0) return -1;
    int status = 0;
    while (waitpid(child, &status, 0) < 0) if (errno != EINTR) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static void install_deb(const char *file) {
    if (access("/usr/bin/dpkg", X_OK) != 0) die("this disk has no dpkg, turn Cydia on when preparing it");
    int status = run_dpkg(file);
    if (status != 0) die("dpkg failed with status %d", status);
    refresh();
    printf("installed %s\n", file);
}

/* packages left in the inbox are installed once, a failed one moves to Inbox/failed */
static void inbox(void) {
    DIR *directory = opendir(INBOX);
    if (!directory) return;
    int dpkg = access("/usr/bin/dpkg", X_OK) == 0 && access("/var/lib/dpkg/status", R_OK) == 0;
    for (struct dirent *item; (item = readdir(directory));) {
        if (!dpkg || !has_suffix(item->d_name, ".deb") || !plain_name(item->d_name)) continue;
        char path[1024];
        snprintf(path, sizeof path, INBOX "/%s", item->d_name);
        if (run_dpkg(path) == 0) { unlink(path); printf("installed %s\n", item->d_name); continue; }
        char failed[1024];
        snprintf(failed, sizeof failed, INBOX "/failed");
        mkdir(failed, 0755);
        snprintf(failed, sizeof failed, INBOX "/failed/%s", item->d_name);
        rename(path, failed);
        printf("failed %s\n", item->d_name);
    }
    closedir(directory);
}

int main(int argc, char **argv) {
    if (argc < 2) die("usage: brighton_ctl apps | install-ipa FILE | remove-app FOLDER | put KIND FILE NAME | zone ID OFFSET | install-deb FILE | inbox | refresh");
    const char *command = argv[1];
    if (strcmp(command, "apps") == 0 && argc == 2) list_apps();
    else if (strcmp(command, "install-ipa") == 0 && argc == 3) install_ipa(argv[2]);
    else if (strcmp(command, "remove-app") == 0 && argc == 3) remove_app(argv[2]);
    else if (strcmp(command, "put") == 0 && argc == 5) put(argv[2], argv[3], argv[4]);
    else if (strcmp(command, "zone") == 0 && argc == 4) {
        char *end = NULL;
        long offset = strtol(argv[3], &end, 10);
        if (!end || *end) die("%s is not an offset", argv[3]);
        set_zone(argv[2], offset);
    }
    else if (strcmp(command, "install-deb") == 0 && argc == 3) install_deb(argv[2]);
    else if (strcmp(command, "inbox") == 0 && argc == 2) inbox();
    else if (strcmp(command, "refresh") == 0 && argc == 2) refresh();
    else die("unknown command or wrong arguments: %s", command);
    fflush(stdout);
    /* a launchd job writes to a file the disk may not hold yet */
    struct stat info;
    if (fstat(STDOUT_FILENO, &info) == 0 && S_ISREG(info.st_mode)) fsync(STDOUT_FILENO);
    return 0;
}
