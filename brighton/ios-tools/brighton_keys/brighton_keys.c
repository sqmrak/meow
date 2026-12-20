// iOS-side: the PC keyboard and clipboard. Brighton's desktop app forwards a host port to tcp 2324 and writes the
// text typed on the PC keyboard there as UTF-8; each character becomes the key down and up a hardware keyboard sends
// (GSEventCreateKeyEvent), posted to the frontmost application (SpringBoard when none is), so it lands in whatever
// text field has focus, in any keyboard layout. Text copied in the ios goes back the same way, to the PC clipboard.
// Run by launchd (dev.brighton.keys) as root.
//
// From the desktop, besides UTF-8 text:
//   0x05 m          modifiers for the next character: 1 shift, 2 control, 4 option, 8 command
//   0x06 lo hi ...  puts the UTF-8 text of that many bytes on the ios pasteboard
//   arrows, Home, End, Page Up and Down, forward delete come as the function key characters U+F700...U+F72D
//   0x07 n NAME s0 s1 s2 s3 ...  an .ipa (or .deb) of s bytes named NAME (n bytes) to install in the running ios
// To the desktop:
//   0x06 lo hi ...  the ios pasteboard changed to this text
//   0x07 st lo hi ...  how an install went (st 0 installed, 1 failed) and its message
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach/mach.h>
#include <netinet/in.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define PORT 2324

// libobjc's autorelease pools, without a public header in the sdk
void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *pool);
#define PASTE_LIMIT 65535

typedef void *GSEventRef;
typedef struct { float x, y; } KeyPoint;
/// GSEventCreateKeyEvent(type, location, characters, unmodified characters, modifiers, key code, ?, ?) (from the
/// 10B500 GraphicsServices: it takes key down 10, key up 11 and 14, and nothing else)
typedef GSEventRef (*CreateKeyEvent)(int32_t type, KeyPoint location, CFStringRef characters, CFStringRef unmodified,
                                     uint32_t modifiers, uint16_t keyCode, uint16_t options7, uint16_t options8);
typedef int32_t *(*GetRecord)(GSEventRef);
typedef void (*SendEvent)(const void *record, mach_port_t port);
typedef void (*SendSystemEvent)(const void *record);
typedef mach_port_t (*CopyNamedPort)(const char *name);
typedef CFStringRef (*CopyFrontmost)(void);

enum { kKeyDown = 10, kKeyUp = 11 };
/// GSEventFlags, as NSEvent's
enum { kShift = 1 << 17, kControl = 1 << 18, kAlternate = 1 << 19, kCommand = 1 << 20 };

static CreateKeyEvent createKeyEvent;
static GetRecord getRecord;
static SendEvent sendEvent;
static SendSystemEvent sendSystemEvent;
static CopyNamedPort copyNamedPort;
static CopyFrontmost copyFrontmost;
static FILE *logFile;
static sigjmp_buf recovery;
static volatile int recovering;
static int client = -1;

static void note(const char *format, ...) {
    if (!logFile) return;
    time_t now = time(NULL);
    char stamp[32];
    strftime(stamp, sizeof stamp, "%H:%M:%S", localtime(&now));
    fprintf(logFile, "%s ", stamp);
    va_list arguments;
    va_start(arguments, format);
    vfprintf(logFile, format, arguments);
    va_end(arguments);
    fputc('\n', logFile);
    fflush(logFile);
}

/// a crash in a private framework is logged and the helper goes on with the next request
static void crashed(int signal) {
    if (!recovering) _exit(1);
    recovering = 0;
    siglongjmp(recovery, signal);
}

static void load(void) {
    void *graphics = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_LAZY);
    void *services = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    if (graphics) {
        // GSEventCreateKeyEvent makes its object with the GSEvent CF type id as it stands, which GSInitialize
        // registers (UIKit calls it in an app): without it, the id is 0 and _CFRuntimeCreateInstance traps
        void (*initialize)(void) = (void (*)(void))dlsym(graphics, "GSInitialize");
        if (initialize) initialize();
        createKeyEvent = (CreateKeyEvent)dlsym(graphics, "GSEventCreateKeyEvent");
        getRecord = (GetRecord)dlsym(graphics, "_GSEventGetGSEventRecord");
        sendEvent = (SendEvent)dlsym(graphics, "GSSendEvent");
        sendSystemEvent = (SendSystemEvent)dlsym(graphics, "GSSendSystemEvent");
        copyNamedPort = (CopyNamedPort)dlsym(graphics, "GSCopyPurpleNamedPort");
    }
    if (services) copyFrontmost = (CopyFrontmost)dlsym(services, "SBSCopyFrontmostApplicationDisplayIdentifier");
    if (!dlopen("/System/Library/Frameworks/UIKit.framework/UIKit", RTLD_LAZY)) note("no UIKit: %s", dlerror());
    note("loaded: keys %p record %p send %p frontmost %p", createKeyEvent, getRecord, sendEvent, copyFrontmost);
}

/// the event port of the frontmost application, SpringBoard's when no application is in front
static mach_port_t target(void) {
    char name[256] = "com.apple.springboard";
    if (copyFrontmost) {
        CFStringRef frontmost = copyFrontmost();
        if (frontmost) {
            if (!CFStringGetCString(frontmost, name, sizeof name, kCFStringEncodingUTF8)) strcpy(name, "com.apple.springboard");
            CFRelease(frontmost);
        }
    }
    return copyNamedPort ? copyNamedPort(name) : MACH_PORT_NULL;
}

/// the USB HID usage of a key, which UIKit goes by for the keys that type nothing
static uint16_t usage(uint16_t character) {
    switch (character) {
    case 0xF700: return 0x52; // up
    case 0xF701: return 0x51; // down
    case 0xF702: return 0x50; // left
    case 0xF703: return 0x4F; // right
    case 0xF729: return 0x4A; // home
    case 0xF72B: return 0x4D; // end
    case 0xF72C: return 0x4B; // page up
    case 0xF72D: return 0x4E; // page down
    case 0xF728: return 0x4C; // forward delete
    case 0x1B: return 0x29;
    case '\r': return 0x28;
    case 0x7F: return 0x2A;
    case '\t': return 0x2B;
    case ' ': return 0x2C;
    }
    if (character >= 'a' && character <= 'z') return (uint16_t)(4 + character - 'a');
    if (character >= 'A' && character <= 'Z') return (uint16_t)(4 + character - 'A');
    if (character >= '1' && character <= '9') return (uint16_t)(0x1E + character - '1');
    if (character == '0') return 0x27;
    return 0;
}

static void post(int32_t type, uint16_t character, uint32_t modifiers, mach_port_t port) {
    CFStringRef string = CFStringCreateWithCharacters(kCFAllocatorDefault, &character, 1);
    KeyPoint origin = {0, 0};
    GSEventRef event = createKeyEvent(type, origin, string, string, modifiers, usage(character), 0, 1);
    CFRelease(string);
    if (!event) return;
    int32_t *record = getRecord(event);
    if (port != MACH_PORT_NULL && sendEvent) sendEvent(record, port);
    else if (sendSystemEvent) sendSystemEvent(record);
    CFRelease(event);
}

static void type(uint16_t character, uint32_t modifiers) {
    if (!createKeyEvent || !getRecord) return;
    int signal = sigsetjmp(recovery, 1);
    if (signal) { note("signal %d typing %04x", signal, character); return; }
    recovering = 1;
    mach_port_t port = target();
    post(kKeyDown, character, modifiers, port);
    post(kKeyUp, character, modifiers, port);
    recovering = 0;
    if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
}

// the general pasteboard, through the objc runtime: UIKit is loaded, never linked
static id generalPasteboard(void) {
    Class pasteboard = objc_getClass("UIPasteboard");
    if (!pasteboard) return nil;
    return ((id (*)(Class, SEL))objc_msgSend)(pasteboard, sel_registerName("generalPasteboard"));
}

/// the pasteboard text last shared either way, so neither side gets its own text back
static uint8_t *lastText;
static size_t lastLength;

static void remember(const uint8_t *bytes, size_t length) {
    uint8_t *copy = malloc(length ? length : 1);
    if (!copy) return;
    memcpy(copy, bytes, length);
    free(lastText);
    lastText = copy;
    lastLength = length;
}

/// the pasteboard text as UTF-8 into buffer (PASTE_LIMIT bytes); -1 when there is none or it can't be read
static long pasteboardText(uint8_t *buffer) {
    long used = -1;
    int signal = sigsetjmp(recovery, 1);
    if (signal) { note("signal %d reading the pasteboard", signal); return -1; }
    recovering = 1;
    // UIPasteboard learns of changes from notifications that a run loop delivers: this helper has none running
    // (and the notifications come on the main queue, which the main run loop drains)
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
    void *pool = objc_autoreleasePoolPush();
    id board = generalPasteboard();
    long changes = board ? ((long (*)(id, SEL))objc_msgSend)(board, sel_registerName("changeCount")) : -1;
    CFStringRef text = board ? (CFStringRef)((id (*)(id, SEL))objc_msgSend)(board, sel_registerName("string")) : NULL;
    static long lastChanges = -2;
    if (changes != lastChanges) {
        // what the pasteboard holds, once a change (for the log only)
        CFArrayRef types = board ? (CFArrayRef)((id (*)(id, SEL))objc_msgSend)(board, sel_registerName("pasteboardTypes")) : NULL;
        CFStringRef described = types ? CFCopyDescription(types) : NULL;
        char typeText[256] = "";
        if (described) { CFStringGetCString(described, typeText, sizeof typeText, kCFStringEncodingUTF8); CFRelease(described); }
        for (char *c = typeText; *c; c++) if (*c == '\n') *c = ' ';
        note("pasteboard %p uid %d changes %ld, text %s, types %s", (void *)board, (int)getuid(), changes, text ? "yes" : "no", typeText);
        lastChanges = changes;
    }
    if (text) {
        CFIndex length = CFStringGetLength(text), count = 0;
        CFStringGetBytes(text, CFRangeMake(0, length), kCFStringEncodingUTF8, '?', false, buffer, PASTE_LIMIT, &count);
        used = count;
    }
    objc_autoreleasePoolPop(pool);
    recovering = 0;
    return used;
}

static void setPasteboard(const uint8_t *bytes, size_t length) {
    int signal = sigsetjmp(recovery, 1);
    if (signal) { note("signal %d setting the pasteboard", signal); return; }
    recovering = 1;
    void *pool = objc_autoreleasePoolPush();
    id board = generalPasteboard();
    CFStringRef text = CFStringCreateWithBytes(kCFAllocatorDefault, bytes, (CFIndex)length, kCFStringEncodingUTF8, false);
    if (board && text) ((void (*)(id, SEL, id))objc_msgSend)(board, sel_registerName("setString:"), (id)text);
    if (text) CFRelease(text);
    objc_autoreleasePoolPop(pool);
    recovering = 0;
    remember(bytes, length);
    note("pasteboard set, %zu bytes", length);
}

static int sendAll(const uint8_t *bytes, size_t length) {
    while (length) {
        ssize_t sent = send(client, bytes, length, 0);
        if (sent <= 0) return -1;
        bytes += sent;
        length -= (size_t)sent;
    }
    return 0;
}

/// sends the pasteboard's text to the desktop when it changed in the ios (looked at twice a second)
static void sharePasteboard(void) {
    static uint8_t message[3 + PASTE_LIMIT];
    long used = pasteboardText(message + 3);
    if (used < 0) {
        if (!lastText) remember(message, 0); // an empty pasteboard at start
        return;
    }
    if (!lastText) { // what was there at start stays
        note("pasteboard at start: %ld bytes", used);
        remember(message + 3, (size_t)used);
        return;
    }
    if ((size_t)used == lastLength && !memcmp(message + 3, lastText, lastLength)) return;
    remember(message + 3, (size_t)used);
    if (client < 0) return;
    message[0] = 6;
    message[1] = (uint8_t)used;
    message[2] = (uint8_t)(used >> 8);
    if (sendAll(message, 3 + (size_t)used)) note("could not send the pasteboard");
    else note("pasteboard shared, %ld bytes", used);
}

// installs run as root, in a process kept from before this helper became mobile: brighton_ctl install-ipa
// unpacks the app into /Applications and makes SpringBoard list it, with the ios running
#define INBOX "/var/mobile/Library/Caches/brighton-install"
#define CONTROL "/usr/libexec/brighton_ctl"
static int installer = -1; // this side of the socket pair to the root process

/// runs a command (no shell: arguments as given) and keeps the end of what it printed
static int run(char *const arguments[], char *output, size_t capacity) {
    int pipes[2];
    if (pipe(pipes)) return -1;
    pid_t child = fork();
    if (child == 0) {
        dup2(pipes[1], 1);
        dup2(pipes[1], 2);
        close(pipes[0]);
        close(pipes[1]);
        execv(arguments[0], arguments);
        _exit(127);
    }
    close(pipes[1]);
    size_t used = 0;
    char buffer[512];
    ssize_t count;
    while ((count = read(pipes[0], buffer, sizeof buffer)) > 0) {
        for (ssize_t i = 0; i < count; i++) {
            if (used + 1 >= capacity) { memmove(output, output + capacity / 2, used - capacity / 2); used -= capacity / 2; }
            output[used++] = buffer[i];
        }
    }
    output[used] = 0;
    close(pipes[0]);
    int status = 0;
    if (child < 0 || waitpid(child, &status, 0) < 0) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/// the root side: one request a line (the path of a downloaded file), one answer (status byte, message, newline)
static void serveInstalls(int socket) {
    FILE *requests = fdopen(socket, "r");
    char path[1024];
    while (requests && fgets(path, sizeof path, requests)) {
        path[strcspn(path, "\n")] = 0;
        size_t length = strlen(path);
        int deb = length > 4 && strcmp(path + length - 4, ".deb") == 0;
        char output[2048] = "";
        char *install[] = {CONTROL, deb ? "install-deb" : "install-ipa", path, NULL};
        int status = run(install, output, sizeof output);
        // an app already there is replaced: brighton_ctl names its folder
        const char *named = strstr(output, "an app named ");
        const char *as = strstr(output, "is already installed as ");
        if (status != 0 && !deb && (named || as)) {
            char folder[256] = "";
            if (as) sscanf(as + strlen("is already installed as "), "%255[^\n]", folder);
            else sscanf(named + strlen("an app named "), "%255[^ \n]", folder);
            size_t size = strlen(folder);
            if (size > 4 && strcmp(folder + size - 4, ".app") == 0) folder[size - 4] = 0;
            if (folder[0]) {
                char removed[1024] = "";
                char *remove[] = {CONTROL, "remove-app", folder, NULL};
                run(remove, removed, sizeof removed);
                status = run(install, output, sizeof output);
            }
        }
        unlink(path);
        for (char *c = output; *c; c++) if (*c == '\n') *c = ' ';
        char answer[2200];
        int size = snprintf(answer, sizeof answer, "%c%s\n", status == 0 ? '0' : '1', output);
        if (write(socket, answer, (size_t)(size < (int)sizeof answer ? size : (int)sizeof answer - 1)) < 0) break;
    }
    _exit(0);
}

static void startInstaller(void) {
    // the files come in as mobile: their folder is made here, as root, and given to mobile
    mkdir(INBOX, 0755);
    if (chown(INBOX, 501, 501)) note("cannot hand %s to mobile", INBOX);
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return;
    pid_t child = fork();
    if (child == 0) {
        close(pair[0]);
        serveInstalls(pair[1]);
    }
    close(pair[1]);
    if (child < 0) close(pair[0]);
    else installer = pair[0];
}

static void reply(int failed, const char *message) {
    size_t length = strlen(message);
    if (length > 60000) length = 60000;
    uint8_t header[4] = {7, (uint8_t)(failed ? 1 : 0), (uint8_t)length, (uint8_t)(length >> 8)};
    if (client >= 0 && (sendAll(header, 4) || sendAll((const uint8_t *)message, length))) note("could not send the install result");
}

/// a whole file came: the root process installs it
static void install(const char *path, const char *name) {
    note("installing %s", name);
    char message[2300];
    if (installer < 0) { reply(1, "no installer process"); return; }
    char request[1100];
    int size = snprintf(request, sizeof request, "%s\n", path);
    char answer[2200];
    size_t used = 0;
    if (write(installer, request, (size_t)size) == size) {
        while (used + 1 < sizeof answer) {
            ssize_t count = read(installer, answer + used, 1);
            if (count <= 0 || answer[used] == '\n') break;
            used++;
        }
    }
    answer[used] = 0;
    int failed = used == 0 || answer[0] != '0';
    snprintf(message, sizeof message, "%s%s%s", name, failed ? ": " : "", failed ? (used > 1 ? answer + 1 : "no answer") : "");
    note("install %s: %s", failed ? "failed" : "done", answer + (used ? 1 : 0));
    reply(failed, message);
}

/// the stream from the desktop: UTF-8 across reads, and the requests above
static void feed(const uint8_t *bytes, size_t count) {
    static uint32_t pending, need, control, modifiers;
    static uint8_t paste[PASTE_LIMIT];
    static size_t pasteLength, pasteHave, pasteHeader;
    // a file: its name, then its size, then its bytes, written as they come
    static int fileStage; // 1 name length, 2 name, 3 size, 4 bytes
    static char fileName[256], filePath[512];
    static size_t nameLength, nameHave, sizeHave;
    static uint32_t fileSize, fileHave;
    static FILE *file;
    for (size_t index = 0; index < count; index++) {
        uint8_t byte = bytes[index];
        if (fileStage == 4) {
            size_t take = count - index;
            if (take > fileSize - fileHave) take = fileSize - fileHave;
            if (file && fwrite(bytes + index, 1, take, file) != take) {
                note("writing %s failed after %u bytes: %s", filePath, fileHave, strerror(errno));
                fclose(file);
                file = NULL;
            }
            fileHave += (uint32_t)take;
            index += take - 1;
            if (fileHave == fileSize) {
                fileStage = 0;
                int closed = file ? fclose(file) : -1;
                if (file && closed) note("closing %s failed: %s", filePath, strerror(errno));
                if (file && closed == 0) { file = NULL; install(filePath, fileName); }
                else {
                    char message[600];
                    snprintf(message, sizeof message, "could not save the file in the ios (%s)", filePath);
                    file = NULL;
                    unlink(filePath);
                    reply(1, message);
                }
            }
            continue;
        }
        if (fileStage == 1) { nameLength = byte; nameHave = 0; fileStage = nameLength ? 2 : 3; sizeHave = 0; fileSize = 0; continue; }
        if (fileStage == 2) {
            // only letters, digits, dots, dashes and underscores reach the path
            char c = (char)byte;
            int plain = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
            if (nameHave < sizeof fileName - 1) fileName[nameHave++] = plain ? c : '_';
            fileName[nameHave] = 0;
            if (nameHave == nameLength || nameHave == sizeof fileName - 1) { fileStage = 3; sizeHave = 0; fileSize = 0; }
            continue;
        }
        if (fileStage == 3) {
            fileSize |= (uint32_t)byte << (8 * sizeHave);
            if (++sizeHave == 4) {
                snprintf(filePath, sizeof filePath, INBOX "/brighton-%ld-%s", (long)time(NULL), fileName[0] ? fileName : "app.ipa");
                file = fopen(filePath, "wb");
                note("receiving %s, %u bytes, as uid %d: %s", filePath, fileSize, (int)getuid(), file ? "open" : strerror(errno));
                fileHave = 0;
                fileStage = 4;
                if (fileSize == 0) { fileStage = 0; if (file) fclose(file); file = NULL; unlink(filePath); reply(1, "empty file"); }
            }
            continue;
        }
        if (pasteHeader) {
            pasteLength |= (size_t)byte << (pasteHeader == 2 ? 0 : 8);
            if (--pasteHeader == 0) {
                pasteHave = 0;
                if (pasteLength == 0) setPasteboard(paste, 0);
            }
            continue;
        }
        if (pasteLength) {
            paste[pasteHave++] = byte;
            if (pasteHave == pasteLength) { setPasteboard(paste, pasteLength); pasteLength = 0; }
            continue;
        }
        if (control == 5) {
            modifiers = (byte & 1 ? kShift : 0) | (byte & 2 ? kControl : 0) | (byte & 4 ? kAlternate : 0) | (byte & 8 ? kCommand : 0);
            control = 0;
            continue;
        }
        uint32_t character = 0x110000;
        if (need) {
            if ((byte & 0xc0) != 0x80) need = 0; // a broken sequence is dropped and the byte read afresh
            else {
                pending = pending << 6 | (byte & 0x3f);
                if (--need) continue;
                character = pending;
            }
        }
        if (character == 0x110000) {
            if (byte == 5) { control = 5; continue; }
            if (byte == 6) { pasteHeader = 2; pasteLength = 0; continue; }
            if (byte == 7) { fileStage = 1; fileName[0] = 0; continue; }
            if ((byte & 0xe0) == 0xc0) { pending = byte & 0x1f; need = 1; continue; }
            if ((byte & 0xf0) == 0xe0) { pending = byte & 0x0f; need = 2; continue; }
            if ((byte & 0xf8) == 0xf0) { pending = 0x110000; need = 3; continue; } // too wide for a UniChar
            if (byte >= 0x80) continue;
            character = byte == '\b' ? 0x7F : byte == '\n' ? '\r' : byte;
        }
        if (character <= 0xFFFF) type((uint16_t)character, modifiers);
        modifiers = 0;
    }
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    int signals[] = {SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGSYS, SIGFPE};
    for (size_t index = 0; index < sizeof signals / sizeof signals[0]; index++) signal(signals[index], crashed);
    logFile = fopen("/var/log/brighton-keys.log", "a");
    // the apps run as mobile, and UIPasteboard of ios 6 keeps the pasteboard in the user's home: as root this
    // helper would have a pasteboard of its own. The log stays open from before
    if (getuid() == 0) {
        startInstaller();
        setenv("HOME", "/var/mobile", 1);
        setenv("CFFIXED_USER_HOME", "/var/mobile", 1);
        setenv("USER", "mobile", 1);
        setenv("LOGNAME", "mobile", 1);
        if (setgid(501) || setuid(501)) note("could not become mobile");
    }
    load();
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    int yes = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
    struct sockaddr_in address = { .sin_len = sizeof address, .sin_family = AF_INET, .sin_port = htons(PORT),
                                   .sin_addr.s_addr = htonl(INADDR_ANY) };
    if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof address) || listen(listener, 4)) {
        note("cannot listen on %d", PORT);
        return 1;
    }
    for (;;) {
        // the pasteboard is looked at twice a second, the sockets in between
        fd_set ready;
        FD_ZERO(&ready);
        FD_SET(listener, &ready);
        if (client >= 0) FD_SET(client, &ready);
        struct timeval wait = {0, 500000};
        int highest = client > listener ? client : listener;
        if (select(highest + 1, &ready, NULL, NULL, &wait) < 0) continue;
        if (FD_ISSET(listener, &ready)) {
            int incoming = accept(listener, NULL, NULL);
            if (incoming >= 0) {
                // the desktop connects again after a restart: the newest connection is the one in use
                if (client >= 0) close(client);
                client = incoming;
                note("connected");
            }
        }
        if (client >= 0 && FD_ISSET(client, &ready)) {
            static uint8_t buffer[65536];
            ssize_t count = read(client, buffer, sizeof buffer);
            if (count > 0) feed(buffer, (size_t)count);
            else {
                note("disconnected");
                close(client);
                client = -1;
            }
        }
        // the pasteboard check pumps the run loop for 20 ms: done on every read it held a large app
        // to about 200 KB/s, so it runs at most four times a second
        struct timeval now;
        gettimeofday(&now, NULL);
        uint64_t nowMs = (uint64_t)now.tv_sec * 1000 + (uint64_t)now.tv_usec / 1000;
        static uint64_t sharedAt;
        if (nowMs - sharedAt >= 250) { sharedAt = nowMs; sharePasteboard(); }
    }
}
