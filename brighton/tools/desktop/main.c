#define _POSIX_C_SOURCE 200809L
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN 1
#endif
#include "brighton_egl.h"
#include "brighton_frame.h"
#include "brighton_ios_gl.h"
#include <GLES3/gl3.h>
#include "brighton_session.h"
#include "brighton_stats.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

enum { INPUT_ERROR = -1, INPUT_CLOSED = -2 };
enum { NANOS_PER_MILLISECOND = 1000000, NANOS_PER_SECOND = 1000000000, FRAME_HZ = 60 };
enum { FRAME_PERIOD_NS = (NANOS_PER_SECOND + FRAME_HZ - 1) / FRAME_HZ };
/* the gl bridge refuses images above 4096 on either side, see brighton_ios_gl_image_bind */
enum { MAX_PANEL_SIDE = 4096, MAX_FRAME_BYTES = MAX_PANEL_SIDE * MAX_PANEL_SIDE * 4 };

static int frame_time(uint64_t *now) {
#ifdef _WIN32
    LARGE_INTEGER counter, frequency;
    if (!QueryPerformanceFrequency(&frequency) || !QueryPerformanceCounter(&counter)) return -1;
    *now = (uint64_t)((double)counter.QuadPart / (double)frequency.QuadPart * NANOS_PER_SECOND);
#else
    struct timespec time;
    if (clock_gettime(CLOCK_MONOTONIC, &time)) return -1;
    *now = (uint64_t)time.tv_sec * NANOS_PER_SECOND + (uint64_t)time.tv_nsec;
#endif
    return 0;
}

static int process_cpu_time(uint64_t *now) {
#ifdef _WIN32
    FILETIME creation, exit, kernel, user;
    if (!GetProcessTimes(GetCurrentProcess(), &creation, &exit, &kernel, &user)) return -1;
    ULARGE_INTEGER kernel_ticks, user_ticks;
    kernel_ticks.LowPart = kernel.dwLowDateTime;
    kernel_ticks.HighPart = kernel.dwHighDateTime;
    user_ticks.LowPart = user.dwLowDateTime;
    user_ticks.HighPart = user.dwHighDateTime;
    *now = (kernel_ticks.QuadPart + user_ticks.QuadPart) * 100;
#else
    struct timespec time;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)) return -1;
    *now = (uint64_t)time.tv_sec * NANOS_PER_SECOND + (uint64_t)time.tv_nsec;
#endif
    return 0;
}

struct performance_sample {
    uint64_t wall, cpu, retired;
};

static int sample_performance(struct performance_sample *previous, uint64_t now, uint64_t retired) {
    uint64_t cpu;
    if (now - previous->wall < NANOS_PER_SECOND / 2) return 0;
    if (process_cpu_time(&cpu)) return -1;
    if (previous->wall && retired >= previous->retired && cpu >= previous->cpu) {
        double elapsed = (double)(now - previous->wall);
        double mips = (double)(retired - previous->retired) * (NANOS_PER_SECOND / 1000000) / elapsed;
        double percent = (double)(cpu - previous->cpu) * 100 / elapsed;
        fprintf(stderr, "brighton-performance %.3f %.3f\n", mips, percent);
    }
    *previous = (struct performance_sample){now, cpu, retired};
    return 0;
}

/* the PC keyboard and clipboard, through brighton_keys in the ios (ios-tools/brighton_keys) and a forward to its
 * port 2324. From the frontend: input event 7 types a character (x the code point, y the modifiers: 1 shift,
 * 2 control, 4 option, 8 command), event 8 adds a character to the text for the ios pasteboard (x the low, y the
 * high 16 bits of the code point) and event 9 puts that text there. Text copied in the ios comes back from the
 * helper and goes to the frontend in the frame stream, as a "frame" 0xFFFF wide whose height is its UTF-8 length.
 * The connection is made at start and made again every 2 s while the ios starts or restarts the helper */
enum { TEXT_INPUT_EVENT = 7, PASTE_CHARACTER_EVENT = 8, PASTE_END_EVENT = 9, INSTALL_CHARACTER_EVENT = 10,
       INSTALL_EVENT = 11, IOS_KEYS_PORT = 2324 };
/* events 10 and 11 install an .ipa or .deb in the running ios: 10 adds a character of the file's path (as 8 does
 * for the pasteboard), 11 sends the file to the helper, which installs it with brighton_ctl. The answer goes to
 * the frontend as a "frame" 0xFFFE wide whose height is its length: a status byte ('0' installed, '1' failed,
 * '2' the ios helper can't be reached) and a UTF-8 message */
enum { INSTALL_PATH_LIMIT = 4096, INSTALL_LIMIT = 0x7fffffff };
static char keys_install_path[INSTALL_PATH_LIMIT];
static size_t keys_install_path_length;
static FILE *keys_install_file;
static uint64_t keys_install_left;
static char keys_install_chunk[65536];
static size_t keys_install_chunk_length, keys_install_chunk_sent;
static char keys_install_answer[1024];
static size_t keys_install_answer_length;
static int keys_install_status = -1;
/* installs dropped while one is under way wait here and go one after another, each answered on its own */
#define INSTALL_QUEUE 16
static char keys_install_queue[INSTALL_QUEUE][INSTALL_PATH_LIMIT];
static int keys_install_queued;
static int keys_install_busy; /* from the header sent until the helper answers */
enum { PASTE_LIMIT = 65535, KEYS_RETRY_NS = 2000000000 };
static uint16_t keys_port;
static uint8_t keys_paste[PASTE_LIMIT];
static size_t keys_paste_length;
/* what the helper sent and is not yet whole */
static uint8_t keys_incoming[3 + PASTE_LIMIT];
static size_t keys_incoming_length;
#ifdef _WIN32
typedef int (WSAAPI *startup_function)(WORD, LPWSADATA);
typedef SOCKET (WSAAPI *socket_function)(int, int, int);
typedef int (WSAAPI *connect_function)(SOCKET, const struct sockaddr *, int);
typedef int (WSAAPI *send_function)(SOCKET, const char *, int, int);
typedef int (WSAAPI *recv_function)(SOCKET, char *, int, int);
typedef int (WSAAPI *ioctl_function)(SOCKET, long, u_long *);
typedef int (WSAAPI *error_function)(void);
typedef int (WSAAPI *close_function)(SOCKET);
static socket_function keys_socket_open;
static connect_function keys_connect;
static send_function keys_send_bytes;
static recv_function keys_receive;
static ioctl_function keys_ioctl;
static error_function keys_error;
static close_function keys_close;
static SOCKET keys_socket = INVALID_SOCKET;
static int keys_ready(void) {
    static int loaded;
    if (!loaded) {
        loaded = 1;
        /* loaded at run time, as winmm is: the build links no socket library */
        HMODULE ws2 = LoadLibraryW(L"ws2_32.dll");
        if (!ws2) return 0;
        startup_function startup = (startup_function)(void *)GetProcAddress(ws2, "WSAStartup");
        keys_socket_open = (socket_function)(void *)GetProcAddress(ws2, "socket");
        keys_connect = (connect_function)(void *)GetProcAddress(ws2, "connect");
        keys_send_bytes = (send_function)(void *)GetProcAddress(ws2, "send");
        keys_receive = (recv_function)(void *)GetProcAddress(ws2, "recv");
        keys_ioctl = (ioctl_function)(void *)GetProcAddress(ws2, "ioctlsocket");
        keys_error = (error_function)(void *)GetProcAddress(ws2, "WSAGetLastError");
        keys_close = (close_function)(void *)GetProcAddress(ws2, "closesocket");
        WSADATA data;
        if (!startup || startup(MAKEWORD(2, 2), &data)) keys_socket_open = NULL;
    }
    return keys_socket_open && keys_connect && keys_send_bytes && keys_receive && keys_ioctl && keys_error && keys_close;
}
#define KEYS_NONE INVALID_SOCKET
static int keys_nonblocking(void) { u_long on = 1; return keys_ioctl(keys_socket, FIONBIO, &on); }
static int keys_would_block(void) { return keys_error() == WSAEWOULDBLOCK; }
#else
static int keys_socket = -1;
#define KEYS_NONE (-1)
static int keys_ready(void) { return 1; }
#define keys_socket_open socket
#define keys_connect(s, a, l) connect(s, a, (socklen_t)(l))
#ifdef MSG_NOSIGNAL
#define keys_send_bytes(s, b, n, f) send(s, b, (size_t)(n), MSG_NOSIGNAL)
#else
#define keys_send_bytes(s, b, n, f) send(s, b, (size_t)(n), f)
#endif
#define keys_receive(s, b, n, f) recv(s, b, (size_t)(n), f)
#define keys_close close
static int keys_nonblocking(void) {
    int flags = fcntl(keys_socket, F_GETFL, 0);
    return flags < 0 || fcntl(keys_socket, F_SETFL, flags | O_NONBLOCK) < 0;
}
static int keys_would_block(void) { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR; }
#endif

static void keys_disconnect(void) {
    if (keys_socket != KEYS_NONE) keys_close(keys_socket);
    keys_socket = KEYS_NONE;
    keys_incoming_length = 0;
}

static int keys_connect_now(void) {
    if (!keys_port || !keys_ready()) return 0;
    keys_socket = keys_socket_open(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (keys_socket == KEYS_NONE) return 0;
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    /* network order by hand: on windows htons is a ws2_32 function, and the build links none */
    uint8_t *port = (uint8_t *)&address.sin_port, *host = (uint8_t *)&address.sin_addr;
    port[0] = (uint8_t)(keys_port >> 8);
    port[1] = (uint8_t)keys_port;
    host[0] = 127;
    host[3] = 1;
    if (keys_connect(keys_socket, (const struct sockaddr *)&address, (int)sizeof(address)) || keys_nonblocking()) {
        keys_disconnect();
        return 0;
    }
    return 1;
}

/* the socket is non-blocking: a full one (the ios is busy) waits a little, then the rest is dropped */
static int keys_send(const char *bytes, int count) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (keys_socket == KEYS_NONE && !keys_connect_now()) return -1;
        int done = 0, waits = 0;
        while (done < count) {
            int sent = keys_send_bytes(keys_socket, bytes + done, count - done, 0);
            if (sent > 0) { done += sent; continue; }
            if (sent < 0 && keys_would_block() && waits++ < 200) {
#ifdef _WIN32
                Sleep(1);
#else
                struct timespec pause = {0, 1000000};
                nanosleep(&pause, NULL);
#endif
                continue;
            }
            break;
        }
        if (done == count) return 0;
        /* a connection the forward dropped (the helper was not up yet) fails here; one fresh try follows */
        keys_disconnect();
    }
    return -1;
}

static int utf8(uint32_t code, char *bytes) {
    if (code < 0x80) { bytes[0] = (char)code; return 1; }
    if (code < 0x800) { bytes[0] = (char)(0xc0 | code >> 6); bytes[1] = (char)(0x80 | (code & 0x3f)); return 2; }
    if (code < 0x10000) {
        bytes[0] = (char)(0xe0 | code >> 12); bytes[1] = (char)(0x80 | ((code >> 6) & 0x3f));
        bytes[2] = (char)(0x80 | (code & 0x3f)); return 3;
    }
    if (code < 0x110000) {
        bytes[0] = (char)(0xf0 | code >> 18); bytes[1] = (char)(0x80 | ((code >> 12) & 0x3f));
        bytes[2] = (char)(0x80 | ((code >> 6) & 0x3f)); bytes[3] = (char)(0x80 | (code & 0x3f)); return 4;
    }
    return 0;
}

static void keys_type(uint32_t code, unsigned modifiers) {
    char bytes[6];
    int count = 0;
    if (code > 0xFFFF) return; /* ios takes one UniChar a key */
    if (modifiers & 15) { bytes[count++] = 5; bytes[count++] = (char)(modifiers & 15); }
    count += utf8(code, bytes + count);
    keys_send(bytes, count);
}

static void keys_paste_add(uint32_t code) {
    char bytes[4];
    int count = utf8(code, bytes);
    if (!count || keys_paste_length + (size_t)count > PASTE_LIMIT) return;
    memcpy(keys_paste + keys_paste_length, bytes, (size_t)count);
    keys_paste_length += (size_t)count;
}

static void keys_paste_send(void) {
    char header[3] = {6, (char)(keys_paste_length & 255), (char)(keys_paste_length >> 8)};
    if (!keys_send(header, 3)) keys_send((const char *)keys_paste, (int)keys_paste_length);
    keys_paste_length = 0;
}

static void keys_install_finish(int status, const char *message) {
    if (keys_install_file) fclose(keys_install_file);
    keys_install_file = NULL;
    keys_install_left = 0;
    keys_install_chunk_length = keys_install_chunk_sent = 0;
    keys_install_status = status;
    keys_install_busy = 0;
    keys_install_answer_length = (size_t)snprintf(keys_install_answer, sizeof(keys_install_answer), "%s", message);
    if (keys_install_answer_length >= sizeof(keys_install_answer)) keys_install_answer_length = sizeof(keys_install_answer) - 1;
}

static FILE *open_utf8(const char *path) {
#ifdef _WIN32
    wchar_t wide[INSTALL_PATH_LIMIT];
    if (!MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, INSTALL_PATH_LIMIT)) return NULL;
    return _wfopen(wide, L"rb");
#else
    return fopen(path, "rb");
#endif
}

/* starts sending the file: its header now, its bytes a chunk a frame-loop pass, see keys_install_pump */
static void keys_install_begin(const char *path) {
    const char *slash = strrchr(path, '/'), *back = strrchr(path, '\\');
    const char *name = slash > back ? slash + 1 : back ? back + 1 : path;
    FILE *file = open_utf8(path);
    if (!file) { keys_install_finish('1', "the file can't be opened"); return; }
    int64_t size = -1;
#ifdef _WIN32
    if (!_fseeki64(file, 0, SEEK_END)) size = _ftelli64(file);
    _fseeki64(file, 0, SEEK_SET);
#else
    if (!fseeko(file, 0, SEEK_END)) size = (int64_t)ftello(file);
    fseeko(file, 0, SEEK_SET);
#endif
    if (size <= 0 || size > INSTALL_LIMIT) { fclose(file); keys_install_finish('1', "the file is empty or larger than 2 GiB"); return; }
    size_t name_length = strlen(name) > 200 ? 200 : strlen(name);
    char header[2 + 200 + 4];
    header[0] = 7;
    header[1] = (char)name_length;
    memcpy(header + 2, name, name_length);
    for (int i = 0; i < 4; i++) header[2 + name_length + i] = (char)((uint64_t)size >> (8 * i));
    if (keys_send(header, (int)(2 + name_length + 4))) { fclose(file); keys_install_finish('2', "the ios helper can't be reached"); return; }
    fprintf(stderr, "[brighton] install: sending %s, %lld bytes\n", name, (long long)size);
    keys_install_file = file;
    keys_install_left = (uint64_t)size;
    keys_install_busy = 1;
}

/* a path came from the frontend: it goes now, or after the installs before it */
static void keys_install_start(void) {
    keys_install_path[keys_install_path_length] = 0;
    keys_install_path_length = 0;
    if (!keys_install_busy && keys_install_status < 0 && !keys_install_queued) { keys_install_begin(keys_install_path); return; }
    if (keys_install_queued == INSTALL_QUEUE) { fprintf(stderr, "[brighton] install: queue full, %s dropped\n", keys_install_path); return; }
    memcpy(keys_install_queue[keys_install_queued++], keys_install_path, INSTALL_PATH_LIMIT);
    fprintf(stderr, "[brighton] install: queued %s (%d waiting)\n", keys_install_path, keys_install_queued);
}

/* the next waiting install, once the answer of the one before has gone to the frontend */
static void keys_install_next(void) {
    if (keys_install_busy || keys_install_status >= 0 || !keys_install_queued) return;
    char path[INSTALL_PATH_LIMIT];
    memcpy(path, keys_install_queue[0], INSTALL_PATH_LIMIT);
    memmove(keys_install_queue[0], keys_install_queue[1], (size_t)(keys_install_queued - 1) * INSTALL_PATH_LIMIT);
    keys_install_queued--;
    keys_install_begin(path);
}


/* sends what the socket takes of the file without waiting, so the frames go on while a large app goes over */
static void keys_install_pump(void) {
    for (int round = 0; round < 16 && keys_install_file; round++) {
        if (keys_install_chunk_sent == keys_install_chunk_length) {
            if (!keys_install_left) { fclose(keys_install_file); keys_install_file = NULL; return; } /* the answer comes later */
            size_t want = keys_install_left < sizeof(keys_install_chunk) ? (size_t)keys_install_left : sizeof(keys_install_chunk);
            keys_install_chunk_length = fread(keys_install_chunk, 1, want, keys_install_file);
            keys_install_chunk_sent = 0;
            if (!keys_install_chunk_length) { keys_disconnect(); keys_install_finish('1', "the file could not be read"); return; }
            keys_install_left -= keys_install_chunk_length;
        }
        if (keys_socket == KEYS_NONE) { keys_install_finish('2', "the ios helper went away"); return; }
        int sent = keys_send_bytes(keys_socket, keys_install_chunk + keys_install_chunk_sent,
                                   (int)(keys_install_chunk_length - keys_install_chunk_sent), 0);
        if (sent > 0) { keys_install_chunk_sent += (size_t)sent; continue; }
        if (sent < 0 && keys_would_block()) return;
        keys_disconnect();
        keys_install_finish('2', "the ios helper went away");
        return;
    }
}

/* reads what the helper sent; a whole pasteboard message goes to the frontend. Returns -1 when the wire failed */
static int keys_poll(FILE *wire, int dimensions, uint64_t now) {
    static uint64_t retry;
    if (keys_install_status >= 0) {
        if (dimensions) {
            size_t length = keys_install_answer_length + 1;
            uint8_t header[4] = {0xFE, 0xFF, (uint8_t)length, (uint8_t)(length >> 8)};
            char status = (char)keys_install_status;
            if (fwrite(header, 1, 4, wire) != 4 || fwrite(&status, 1, 1, wire) != 1 ||
                fwrite(keys_install_answer, 1, keys_install_answer_length, wire) != keys_install_answer_length || fflush(wire))
                return -1;
        }
        fprintf(stderr, "[brighton] install: %c %s\n", keys_install_status, keys_install_answer);
        keys_install_status = -1;
    }
    keys_install_next();
    if (keys_install_file) keys_install_pump();
    if (keys_socket == KEYS_NONE) {
        if (!keys_port || now < retry) return 0;
        retry = now + KEYS_RETRY_NS;
        if (!keys_connect_now()) return 0;
    }
    for (;;) {
        if (keys_incoming_length == sizeof(keys_incoming)) keys_incoming_length = 0;
        int count = keys_receive(keys_socket, (char *)keys_incoming + keys_incoming_length,
                                 (int)(sizeof(keys_incoming) - keys_incoming_length), 0);
        if (count == 0 || (count < 0 && !keys_would_block())) {
            /* the forward ends a connection the helper never took: tried again later */
            keys_disconnect();
            retry = now + KEYS_RETRY_NS;
            return 0;
        }
        if (count < 0) break;
        keys_incoming_length += (size_t)count;
    }
    while (keys_incoming_length >= 4 && keys_incoming[0] == 7) {
        size_t length = keys_incoming[2] | (size_t)keys_incoming[3] << 8;
        if (keys_incoming_length < 4 + length) break;
        char message[1024];
        size_t copy = length < sizeof(message) - 1 ? length : sizeof(message) - 1;
        memcpy(message, keys_incoming + 4, copy);
        message[copy] = 0;
        keys_install_finish(keys_incoming[1] ? '1' : '0', message);
        memmove(keys_incoming, keys_incoming + 4 + length, keys_incoming_length - 4 - length);
        keys_incoming_length -= 4 + length;
    }
    while (keys_incoming_length >= 3) {
        if (keys_incoming[0] == 7) break;
        if (keys_incoming[0] != 6) { keys_incoming_length = 0; break; }
        size_t length = keys_incoming[1] | (size_t)keys_incoming[2] << 8;
        if (keys_incoming_length < 3 + length) break;
        if (dimensions) {
            uint8_t header[4] = {0xFF, 0xFF, (uint8_t)length, (uint8_t)(length >> 8)};
            if (fwrite(header, 1, 4, wire) != 4 || fwrite(keys_incoming + 3, 1, length, wire) != length || fflush(wire))
                return -1;
        }
        fprintf(stderr, "[brighton] clipboard: %zu bytes from the ios\n", length);
        memmove(keys_incoming, keys_incoming + 3 + length, keys_incoming_length - 3 - length);
        keys_incoming_length -= 3 + length;
    }
    return 0;
}

static int read_input(uint8_t *buffer, size_t capacity, int timeout_ms) {
#ifdef _WIN32
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    DWORD available = 0, count = 0;
    if (!PeekNamedPipe(input, NULL, 0, NULL, &available, NULL)) {
        DWORD error = GetLastError();
        if (error == ERROR_BROKEN_PIPE || error == ERROR_NO_DATA) return INPUT_CLOSED;
        fprintf(stderr, "Brighton input pipe: Windows error %lu\n", (unsigned long)error);
        return INPUT_ERROR;
    }
    if (!available) {
        /* anonymous windows pipes cannot be polled */
        if (timeout_ms > 0) Sleep((DWORD)timeout_ms);
        return 0;
    }
    if (ReadFile(input, buffer, available < capacity ? available : (DWORD)capacity, &count, NULL))
        return count ? (int)count : INPUT_CLOSED;
    DWORD error = GetLastError();
    if (error == ERROR_BROKEN_PIPE || error == ERROR_NO_DATA) return INPUT_CLOSED;
    fprintf(stderr, "Brighton input read: Windows error %lu\n", (unsigned long)error);
    return INPUT_ERROR;
#else
    struct pollfd input = {STDIN_FILENO, POLLIN, 0};
    int ready = poll(&input, 1, timeout_ms);
    if (ready < 0 && errno == EINTR) return 0;
    if (ready <= 0) return ready;
    ssize_t count;
    do { count = read(input.fd, buffer, capacity); } while (count < 0 && errno == EINTR);
    if (count < 0) return INPUT_ERROR;
    return count ? (int)count : INPUT_CLOSED;
#endif
}

static FILE *open_wire(void) {
    fflush(stdout);
#ifdef _WIN32
    int out = _fileno(stdout);
    int fd = _dup(out);
    if (fd < 0) return NULL;
    FILE *wire = NULL;
    if (_setmode(fd, _O_BINARY) >= 0) wire = _fdopen(fd, "wb");
    /* a frame is megabytes: the default 4 KiB buffer turns each into hundreds of pipe writes */
    if (wire) setvbuf(wire, NULL, _IOFBF, 1 << 20);
    if (wire && _dup2(_fileno(stderr), out) == 0) return wire;
    if (wire) fclose(wire);
    else _close(fd);
#else
    int fd = dup(STDOUT_FILENO);
    if (fd < 0) return NULL;
    FILE *wire = fdopen(fd, "wb");
    if (wire && dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 && signal(SIGPIPE, SIG_IGN) != SIG_ERR) return wire;
    if (wire) fclose(wire);
    else close(fd);
#endif
    return NULL;
}

/* the panel geometry a session drives: the iPod touch 3 is 320 x 480, the iPad 768 x 1024
   and the iPod touch 4 640 x 960. the ios rotates inside the panel, so the scanout keeps
   the portrait size and a presented frame may only swap the two sides */
struct screen {
    EGLDisplay display;
    EGLContext context;
    EGLSurface surface;
    GLuint texture, framebuffer;
    uint32_t panel_width, panel_height;
    uint8_t *pixels;
    size_t capacity;
    uint8_t *previous;
    size_t previous_length;
    uint32_t previous_width, previous_height;
    int previous_mode;
    int emitted;
    /* the frames are read back through two pixel buffers, so the frame loop never waits for the gpu: a frame
     * is read into one while the other's earlier frame is copied out. 0 buffers: glReadPixels, waiting */
    GLuint pbo[2];
    GLsync fence[2];
    uint32_t pbo_width[2], pbo_height[2];
    int pbo_top[2];
    /* in flight in the order they were read: [0] the older */
    int flight[2], in_flight;
};

static int screen_open(struct screen *screen) {
    screen->display = brighton_egl_acquire();
    if (screen->display == EGL_NO_DISPLAY) return -1;
    EGLConfig config;
    EGLint count;
    const EGLint attributes[] = {EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE,
        EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    const EGLint client[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    const EGLint client3[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
    const EGLint size[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
    if (!eglChooseConfig(screen->display, attributes, &config, 1, &count) || count != 1) return -1;
    /* ES 3 has the pixel buffers for the read back; ES 2 is the fallback, waiting on glReadPixels */
    int sync_read = getenv("BRIGHTON_DESKTOP_SYNC_READ") != NULL;
    screen->context = sync_read ? EGL_NO_CONTEXT : eglCreateContext(screen->display, config, EGL_NO_CONTEXT, client3);
    int es3 = screen->context != EGL_NO_CONTEXT;
    if (!es3) screen->context = eglCreateContext(screen->display, config, EGL_NO_CONTEXT, client);
    screen->surface = eglCreatePbufferSurface(screen->display, config, size);
    if (screen->context == EGL_NO_CONTEXT || screen->surface == EGL_NO_SURFACE ||
        !eglMakeCurrent(screen->display, screen->surface, screen->surface, screen->context)) return -1;
    glGenTextures(1, &screen->texture);
    glGenFramebuffers(1, &screen->framebuffer);
    if (es3) {
        glGenBuffers(2, screen->pbo);
        if (!screen->pbo[0] || !screen->pbo[1]) { glDeleteBuffers(2, screen->pbo); screen->pbo[0] = screen->pbo[1] = 0; }
    }
    fprintf(stderr, "[brighton] display read back: %s\n", screen->pbo[0] ? "pixel buffers (ES 3)" : "glReadPixels");
    return screen->texture && screen->framebuffer ? 0 : -1;
}

/* buffers follow the session's panel size; acquire may hand back the landscape frame,
   which has the same number of bytes */
static int screen_reserve(struct screen *screen, uint32_t width, uint32_t height) {
    if (!width || !height || width > MAX_PANEL_SIDE || height > MAX_PANEL_SIDE) return -1;
    size_t bytes = (size_t)width * height * 4;
    if (bytes > MAX_FRAME_BYTES) return -1;
    if (bytes > screen->capacity) {
        uint8_t *pixels = realloc(screen->pixels, bytes);
        if (!pixels) return -1;
        screen->pixels = pixels;
        uint8_t *previous = realloc(screen->previous, bytes);
        if (!previous) return -1;
        screen->previous = previous;
        screen->capacity = bytes;
    }
    return 0;
}

static int screen_close(const struct screen *screen) {
    if (screen->display == EGL_NO_DISPLAY) return 0;
    int failed = 0;
    if (eglGetCurrentContext() == screen->context && screen->context != EGL_NO_CONTEXT) {
        for (int i = 0; i < 2; i++) if (screen->fence[i]) glDeleteSync(screen->fence[i]);
        if (screen->pbo[0]) glDeleteBuffers(2, screen->pbo);
        glDeleteFramebuffers(1, &screen->framebuffer);
        glDeleteTextures(1, &screen->texture);
        if (!eglMakeCurrent(screen->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT)) failed = 1;
    }
    if (screen->context != EGL_NO_CONTEXT && !eglDestroyContext(screen->display, screen->context)) failed = 1;
    if (screen->surface != EGL_NO_SURFACE && !eglDestroySurface(screen->display, screen->surface)) failed = 1;
    if (brighton_egl_release(screen->display)) failed = 1;
    return failed;
}

struct wire_frame {
    const uint8_t *pixels;
    uint32_t width, height;
};

/* 1: the guest has nothing new, 0: out describes a frame, -1: the display failed */
/* rows bottom to top in a frame with the gl origin, top to bottom on the wire */
static void copy_rows(uint8_t *to, const uint8_t *from, uint32_t width, uint32_t height, int top_origin) {
    size_t row = (size_t)width * 4;
    if (top_origin) { memcpy(to, from, row * height); return; }
    for (uint32_t y = 0; y < height; y++) memcpy(to + (size_t)y * row, from + (size_t)(height - y - 1) * row, row);
}

/* the frame read longest ago, once the gpu has written it (wait: however long that takes) */
static int buffered_collect(struct screen *screen, struct wire_frame *out, int wait) {
    if (!screen->in_flight) return 1;
    int slot = screen->flight[0];
    GLenum state = glClientWaitSync(screen->fence[slot], wait ? GL_SYNC_FLUSH_COMMANDS_BIT : 0,
                                    wait ? 100000000u : 0);
    if (state == GL_TIMEOUT_EXPIRED) return 1;
    if (state == GL_WAIT_FAILED) return -1;
    glDeleteSync(screen->fence[slot]);
    screen->fence[slot] = 0;
    screen->flight[0] = screen->flight[1];
    screen->in_flight--;
    uint32_t width = screen->pbo_width[slot], height = screen->pbo_height[slot];
    if (screen_reserve(screen, width, height)) return -1;
    size_t bytes = (size_t)width * height * 4;
    glBindBuffer(GL_PIXEL_PACK_BUFFER, screen->pbo[slot]);
    const uint8_t *mapped = glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, (GLsizeiptr)bytes, GL_MAP_READ_BIT);
    if (!mapped) { glBindBuffer(GL_PIXEL_PACK_BUFFER, 0); return -1; }
    copy_rows(screen->pixels, mapped, width, height, screen->pbo_top[slot]);
    int unmapped = glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    if (!unmapped) return -1;
    out->pixels = screen->pixels;
    out->width = width;
    out->height = height;
    return 0;
}

/* the ios frames read back without waiting: a new frame is read into a free pixel buffer and fenced, a fenced
 * one the gpu has finished is copied out. A frame is on the wire a poll (4 ms) after it was presented */
static int capture_buffered(struct screen *screen, struct wire_frame *out) {
    if (screen->in_flight < 2) {
        struct brighton_gl_frame frame;
        int result = brighton_ios_gl_acquire(screen->texture, &frame);
        if (result != BRIGHTON_GL_BUSY && result != BRIGHTON_GL_STALE) {
            if (result) return -1;
            int slot = screen->in_flight ? 1 - screen->flight[0] : 0;
            size_t bytes = (size_t)frame.width * frame.height * 4;
            int read = -1;
            glBindFramebuffer(GL_FRAMEBUFFER, screen->framebuffer);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, screen->texture, 0);
            if (bytes <= MAX_FRAME_BYTES && glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
                glBindBuffer(GL_PIXEL_PACK_BUFFER, screen->pbo[slot]);
                GLint have = 0;
                glGetBufferParameteriv(GL_PIXEL_PACK_BUFFER, GL_BUFFER_SIZE, &have);
                if ((size_t)have < bytes) glBufferData(GL_PIXEL_PACK_BUFFER, (GLsizeiptr)bytes, NULL, GL_STREAM_READ);
                glReadPixels(0, 0, (GLsizei)frame.width, (GLsizei)frame.height, GL_RGBA, GL_UNSIGNED_BYTE, 0);
                glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
                screen->fence[slot] = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
                if (glGetError() == GL_NO_ERROR && screen->fence[slot]) read = 0;
            }
            /* the release fences the read: the ios draws into the image again only once the gpu has read it */
            if (brighton_ios_gl_release(frame.lease) || read) return -1;
            screen->pbo_width[slot] = frame.width;
            screen->pbo_height[slot] = frame.height;
            screen->pbo_top[slot] = frame.top_origin;
            screen->flight[screen->in_flight++] = slot;
        }
    }
    /* both buffers busy: the older frame is waited for, so a new one has room on the next poll */
    return buffered_collect(screen, out, screen->in_flight == 2);
}

static int capture(struct screen *screen, uint64_t token, struct wire_frame *out) {
    int32_t lit, boot;
    if (brighton_session_panel_lit(token, &lit) || brighton_session_boot_screen(token, &boot)) return -1;
    int mode = !lit ? 0 : boot ? 1 : 2;
    if (mode != screen->previous_mode) {
        brighton_ios_gl_panel_lit(lit);
        /* the first frame after a lit, boot or dark transition must reach the frontend */
        screen->emitted = 0;
        screen->previous_mode = mode;
    }
    if (!lit) {
        if (screen->emitted) return 1;
        /* keep a sleeping guest in the last displayed orientation */
        out->width = screen->previous_width ? screen->previous_width : screen->panel_width;
        out->height = screen->previous_height ? screen->previous_height : screen->panel_height;
        size_t length = (size_t)out->width * out->height * 4;
        memset(screen->pixels, 0, length);
        for (size_t i = 3; i < length; i += 4) screen->pixels[i] = 255;
        out->pixels = screen->pixels;
        return 0;
    }
    if (boot) {
        if (brighton_session_frame(token, screen->pixels, screen->capacity)) return -1;
        /* the boot framebuffer is bgra, the wire carries rgba */
        for (size_t i = 0; i < (size_t)screen->panel_width * screen->panel_height * 4; i += 4) {
            uint8_t blue = screen->pixels[i];
            screen->pixels[i] = screen->pixels[i + 2];
            screen->pixels[i + 2] = blue;
        }
        out->pixels = screen->pixels;
        out->width = screen->panel_width;
        out->height = screen->panel_height;
        return 0;
    }
    if (screen->pbo[0]) return capture_buffered(screen, out);
    struct brighton_gl_frame frame;
    int result = brighton_ios_gl_acquire(screen->texture, &frame);
    if (result == BRIGHTON_GL_BUSY || result == BRIGHTON_GL_STALE) return 1;
    if (result) return -1;
    result = -1;
    if (screen_reserve(screen, frame.width, frame.height)) {
        brighton_ios_gl_release(frame.lease);
        return -1;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, screen->framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, screen->texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        glReadPixels(0, 0, (GLsizei)frame.width, (GLsizei)frame.height, GL_RGBA, GL_UNSIGNED_BYTE, screen->pixels);
        if (glGetError() == GL_NO_ERROR) result = 0;
    }
    if (brighton_ios_gl_release(frame.lease) || result) return -1;
    if (!frame.top_origin) {
        size_t row = (size_t)frame.width * 4;
        uint8_t swap[4096 * 4];
        if (row > sizeof(swap)) return -1;
        for (uint32_t y = 0; y < frame.height / 2; y++) {
            uint8_t *top = screen->pixels + (size_t)y * row;
            uint8_t *bottom = screen->pixels + (size_t)(frame.height - y - 1) * row;
            memcpy(swap, top, row);
            memcpy(top, bottom, row);
            memcpy(bottom, swap, row);
        }
    }
    out->pixels = screen->pixels;
    out->width = frame.width;
    out->height = frame.height;
    return 0;
}

/* frames repeat while the ios is static, the frontend only needs the ones that changed */
static int frame_changed(struct screen *screen, const struct wire_frame *frame) {
    size_t length = (size_t)frame->width * frame->height * 4;
    if (!screen->emitted || screen->previous_width != frame->width ||
        screen->previous_height != frame->height || screen->previous_length != length)
        return 1;
    return memcmp(screen->previous, frame->pixels, length) != 0;
}

static void frame_commit(struct screen *screen, const struct wire_frame *frame) {
    size_t length = (size_t)frame->width * frame->height * 4;
    /* capture owns both equal-sized buffers and the wire has consumed this one */
    uint8_t *next = screen->previous;
    screen->previous = screen->pixels;
    screen->pixels = next;
    screen->previous_length = length;
    screen->previous_width = frame->width;
    screen->previous_height = frame->height;
    screen->emitted = 1;
}

static int put(uint16_t value, FILE *wire) {
    uint8_t bytes[] = {value & 255, value >> 8};
    return fwrite(bytes, 1, sizeof(bytes), wire) == sizeof(bytes) ? 0 : -1;
}

/* a stream frontend announces the dimensioned frames in its environment and then reads each
   frame's width and height before the pixels. without it the frontend gets the panel-sized
   frames older builds wrote, so a frontend that does not know the iPad or iPod touch 3 size
   still reads the iPod touch 4 stream */
static const uint8_t dimensioned_magic[] = {'B', 'W', 2, 0};

/* BRIGHTON_DESKTOP_RECORD=FILE keeps what is shown, for a video of a run: each frame at half size as RGB, after a
 * header of its time (nanoseconds, uint64) and half width and height (uint16 each), little endian */
static FILE *record_file;
static uint8_t *record_row;
static void record_frame(const struct wire_frame *frame, uint64_t when) {
    uint32_t width = frame->width / 2, height = frame->height / 2;
    if (!record_file || !width || !height) return;
    uint8_t *row = realloc(record_row, (size_t)width * 3);
    if (!row) return;
    record_row = row;
    uint8_t header[12];
    for (int i = 0; i < 8; i++) header[i] = (uint8_t)(when >> (8 * i));
    header[8] = (uint8_t)width; header[9] = (uint8_t)(width >> 8);
    header[10] = (uint8_t)height; header[11] = (uint8_t)(height >> 8);
    if (fwrite(header, 1, 12, record_file) != 12) { fclose(record_file); record_file = NULL; return; }
    for (uint32_t y = 0; y < height; y++) {
        const uint8_t *source = frame->pixels + (size_t)(y * 2) * frame->width * 4;
        for (uint32_t x = 0; x < width; x++) {
            row[x * 3] = source[x * 8];
            row[x * 3 + 1] = source[x * 8 + 1];
            row[x * 3 + 2] = source[x * 8 + 2];
        }
        if (fwrite(row, 1, (size_t)width * 3, record_file) != (size_t)width * 3) { fclose(record_file); record_file = NULL; return; }
    }
}

static int write_frame(FILE *wire, const struct wire_frame *frame, int dimensions) {
    if (dimensions && (put((uint16_t)frame->width, wire) || put((uint16_t)frame->height, wire))) return -1;
    size_t length = (size_t)frame->width * frame->height * 4;
    return fwrite(frame->pixels, 1, length, wire) == length ? 0 : -1;
}

#ifdef _WIN32
/* Sleep rounds up to the 15.6 ms system tick, which held the 60 Hz frame loop near 32 Hz and
   delayed input as much. a 1 ms timer resolution for the life of the runtime fixes both */
static void fine_timer(void) {
    HMODULE winmm = LoadLibraryW(L"winmm.dll");
    if (!winmm) return;
    typedef unsigned (__stdcall *period_function)(unsigned);
    period_function begin = (period_function)(void *)GetProcAddress(winmm, "timeBeginPeriod");
    if (begin) begin(1);
}
#endif

/* with BRIGHTON_DESKTOP_PROFILE, every 5 s the change of each engine, hook and gl counter that moved, so a slow
   stretch of ios can be told apart: time in translated code, in the interpreter, in the gl driver or waiting */
static void profile_counters(uint64_t token, uint64_t elapsed) {
    static uint64_t engine_before[1024], gl_before[BRIGHTON_STAT_COUNT];
    static int primed;
    static char names[1 << 16];
    uint64_t engine[1024], gl[BRIGHTON_STAT_COUNT];
    size_t count = 0, length = 0;
    if (brighton_session_statistics(token, engine, 1024, &count) || count > 1024) return;
    if (brighton_session_statistic_names(token, names, sizeof(names), &length)) return;
    brighton_stats_read(gl, BRIGHTON_STAT_COUNT);
    if (primed) {
        fprintf(stderr, "[brighton] counters over %llu ms:", (unsigned long long)(elapsed / NANOS_PER_MILLISECOND));
        char *line = names;
        for (size_t i = 0; i < count && *line; i++) {
            char *tab = strchr(line, '\t'), *end = strchr(line, '\n');
            if (!tab || !end) break;
            int level = tab[1] == '1';
            uint64_t value = level ? engine[i] : engine[i] - engine_before[i];
            if (value) fprintf(stderr, " %.*s=%llu", (int)(tab - line), line, (unsigned long long)value);
            line = end + 1;
        }
        for (size_t i = 0; i < BRIGHTON_STAT_COUNT; i++) {
            int level = brighton_stats_level(i) == 1;
            uint64_t value = level ? gl[i] : gl[i] - gl_before[i];
            if (value) fprintf(stderr, " %s=%llu", brighton_stats_name(i), (unsigned long long)value);
        }
        fputc('\n', stderr);
        fflush(stderr);
    }
    memcpy(engine_before, engine, count * sizeof(uint64_t));
    memcpy(gl_before, gl, sizeof(gl));
    primed = 1;
}

static int run(struct screen *screen, uint64_t token, FILE *wire, int dimensions) {
#ifdef _WIN32
    fine_timer();
#endif
    uint8_t event[5];
    size_t used = 0;
    int performance = getenv("BRIGHTON_DESKTOP_PERFORMANCE") != NULL;
    struct performance_sample sample = {0};
    uint64_t deadline, now;
    if (frame_time(&deadline)) return -1;
    uint64_t drained = 0, tabled = 0;
    /* what the frame loop spent, reported with the performance samples */
    uint64_t wire_since = 0, wire_frames = 0, wire_capture = 0, wire_write = 0, wire_loops = 0;
    /* the ios presents up to 60 frames a second and polled at the same rate, its frames and the polls drift
     * against each other: two presents land between polls and the first is never shown (45 of 60 reached the
     * window). A poll that finds no new frame costs next to nothing, so the frames are looked for at 250 Hz.
     * BRIGHTON_DESKTOP_POLL_HZ sets another rate */
    const char *record = getenv("BRIGHTON_DESKTOP_RECORD");
    if (record && *record && !record_file) record_file = fopen(record, "wb");
    uint64_t poll_period = NANOS_PER_SECOND / 250;
    const char *poll_hz = getenv("BRIGHTON_DESKTOP_POLL_HZ");
    if (poll_hz && atoi(poll_hz) >= 30 && atoi(poll_hz) <= 1000) poll_period = NANOS_PER_SECOND / (uint64_t)atoi(poll_hz);
    for (;;) {
        if (frame_time(&now)) return -1;
        uint64_t delay = deadline > now ? deadline - now : 0;
        int timeout = (int)((delay + NANOS_PER_MILLISECOND - 1) / NANOS_PER_MILLISECOND);
        int count = read_input(event + used, sizeof(event) - used, timeout);
        if (count == INPUT_CLOSED) return used ? -1 : 0;
        if (count < 0) return -1;
        if (count) {
            used += (size_t)count;
            if (used == sizeof(event)) {
                unsigned x = event[1] | (unsigned)event[2] << 8;
                unsigned y = event[3] | (unsigned)event[4] << 8;
                if (event[0] >= TEXT_INPUT_EVENT && event[0] <= INSTALL_EVENT) {
                    if (event[0] == TEXT_INPUT_EVENT) keys_type(x, y);
                    else if (event[0] == PASTE_CHARACTER_EVENT) keys_paste_add(x | (uint32_t)y << 16);
                    else if (event[0] == PASTE_END_EVENT) keys_paste_send();
                    else if (event[0] == INSTALL_CHARACTER_EVENT) {
                        char bytes[4];
                        int count = utf8(x | (uint32_t)y << 16, bytes);
                        if (keys_install_path_length + (size_t)count < INSTALL_PATH_LIMIT) {
                            memcpy(keys_install_path + keys_install_path_length, bytes, (size_t)count);
                            keys_install_path_length += (size_t)count;
                        }
                    } else keys_install_start();
                    used = 0;
                    continue;
                }
                if (event[0] > 6 || x >= screen->panel_width || y >= screen->panel_height ||
                    brighton_session_input(token, event[0], 0, x, y, event[0] <= 2 || x != 0)) return -1;
                used = 0;
            }
        }
        if (frame_time(&now)) return -1;
        if (now < deadline) continue;
        if (keys_poll(wire, dimensions, now)) return errno == EPIPE ? 0 : -1;
        int32_t state, jit;
        uint64_t retired, time;
        if (brighton_session_snapshot(token, &state, &retired, &time, &jit)) return -1;
        if (state == BRIGHTON_IOS_SHUT_DOWN || state == BRIGHTON_IOS_STOPPED) return 0;
        if (state == BRIGHTON_IOS_PANICKED || state == BRIGHTON_IOS_HALTED) return -1;
        if (performance && sample_performance(&sample, now, retired)) {
            fprintf(stderr, "Brighton: could not read process CPU time\n");
            performance = 0;
        }
        if (performance && now - drained >= NANOS_PER_SECOND) {
            char messages[4096];
            drained = now;
            for (int chunk = 0; chunk < 64 && !brighton_session_messages(token, messages, sizeof(messages)) && messages[0]; chunk++)
                fputs(messages, stderr);
            fflush(stderr);
        }
        if (performance && getenv("BRIGHTON_DESKTOP_PROFILE") && now - tabled >= 30ull * NANOS_PER_SECOND) {
            static char tables[1 << 16];
            size_t length = 0;
            tabled = now;
            if (!brighton_session_tables(token, tables, sizeof(tables), &length) && tables[0]) {
                fputs(tables, stderr);
                fflush(stderr);
            }
        }
        struct wire_frame frame;
        uint64_t captured;
        int result = capture(screen, token, &frame);
        if (result < 0) return -1;
        if (frame_time(&captured)) return -1;
        wire_capture += captured - now;
        wire_loops++;
        /* the old stream has no room for a size: a landscape frame only fits the dimensioned one */
        if (!result && !dimensions &&
            (size_t)frame.width * frame.height != (size_t)screen->panel_width * screen->panel_height) {
            fprintf(stderr, "Brighton: the guest presented a %u x %u frame; set BRIGHTON_DESKTOP_FRAMES "
                "for the dimensioned stream\n", frame.width, frame.height);
            return -1;
        }
        if (!result && frame_changed(screen, &frame)) {
            uint64_t started, written;
            if (frame_time(&started)) return -1;
            if (write_frame(wire, &frame, dimensions) || fflush(wire)) return errno == EPIPE ? 0 : -1;
            if (frame_time(&written)) return -1;
            record_frame(&frame, now);
            frame_commit(screen, &frame);
            wire_write += written - started;
            wire_frames++;
        }
        if (performance) {
            if (!wire_since) wire_since = now;
            if (now - wire_since >= 5ull * NANOS_PER_SECOND) {
                fprintf(stderr, "[brighton] wire: %llu frames, %llu polls, capture %llu ms, write %llu ms of %llu\n",
                    (unsigned long long)wire_frames, (unsigned long long)wire_loops,
                    (unsigned long long)(wire_capture / NANOS_PER_MILLISECOND),
                    (unsigned long long)(wire_write / NANOS_PER_MILLISECOND),
                    (unsigned long long)((now - wire_since) / NANOS_PER_MILLISECOND));
                fflush(stderr);
                if (getenv("BRIGHTON_DESKTOP_PROFILE")) profile_counters(token, now - wire_since);
                wire_since = now;
                wire_frames = wire_capture = wire_write = wire_loops = 0;
            }
        }
        if (frame_time(&now)) return -1;
        deadline = brighton_frame_next_deadline(deadline, now, poll_period);
    }
}

static int desktop_main(int argc, char **argv) {
    if (argc != 4 && argc != 5) {
        fprintf(stderr, "usage: brighton-desktop KERNEL TREE DISK [DESKTOP_NETD]\n");
        return 2;
    }
#ifndef _WIN32
    if ((argc == 5 ? setenv("BRIGHTON_DESKTOP_NETD", argv[4], 1) : unsetenv("BRIGHTON_DESKTOP_NETD")) != 0) {
        perror("configure Brighton network");
        return 1;
    }
#endif
    /* swift and native driver diagnostics share stderr, leaving stdout for the frame stream */
    FILE *wire = open_wire();
    if (!wire) {
        perror("open Brighton frame stream");
        return 1;
    }

    struct screen screen;
    memset(&screen, 0, sizeof(screen));
    screen.display = EGL_NO_DISPLAY;
    screen.previous_mode = -1;
    uint64_t token = 0;
    int failed = 1;
    if (screen_open(&screen)) {
        fprintf(stderr, "Brighton: EGL setup failed (0x%x)\n", eglGetError());
        goto done;
    }
    if (brighton_set_gl_backend(brighton_ios_gl_create, brighton_ios_gl_destroy, brighton_ios_gl_error,
        brighton_ios_gl_arity, brighton_ios_gl_string, brighton_ios_gl_execute, brighton_ios_gl_image_bind,
        brighton_ios_gl_image_upload, brighton_ios_gl_image_present, brighton_ios_gl_drawable, brighton_ios_gl_image_read)) {
        fprintf(stderr, "Brighton: could not register the GL driver\n");
        goto done;
    }
    char error[1024] = {0};
    if (getenv("BRIGHTON_DESKTOP_PROFILE")) {
        brighton_set_diagnostics(1);
        brighton_stats_enable(1);
    }
    token = brighton_session_create(argv[1], strlen(argv[1]), argv[2], strlen(argv[2]), argv[3], strlen(argv[3]),
        1, error, sizeof(error));
    if (!token) { fprintf(stderr, "Brighton: %s\n", error); goto done; }
    int32_t width, height;
    if (brighton_session_display_size(token, &width, &height) || width <= 0 || height <= 0 ||
        width > MAX_PANEL_SIDE || height > MAX_PANEL_SIDE) {
        fprintf(stderr, "Brighton: the guest has no usable panel\n");
        goto done;
    }
    screen.panel_width = (uint32_t)width;
    screen.panel_height = (uint32_t)height;
    if (screen_reserve(&screen, screen.panel_width, screen.panel_height)) {
        fprintf(stderr, "Brighton: could not allocate a %d x %d frame\n", width, height);
        goto done;
    }
    uint16_t port;
    if (brighton_session_forward(token, 0, 0, 22, &port, error, sizeof(error))) {
        fprintf(stderr, "Brighton SSH: %s\n", error);
        goto done;
    }
    /* without the forward the keyboard is off; the ios runs the same */
    if (brighton_session_forward(token, 0, 0, IOS_KEYS_PORT, &keys_port, error, sizeof(error))) {
        fprintf(stderr, "Brighton keyboard: %s\n", error);
        keys_port = 0;
    } else fprintf(stderr, "[brighton] keyboard: ios port %d forwarded to %u\n", IOS_KEYS_PORT, (unsigned)keys_port);
    if (brighton_session_start(token)) {
        fprintf(stderr, "Brighton: could not start iOS\n");
        goto done;
    }
    /* a frontend maps pointer positions into the portrait panel and sizes the window from the frames */
    if (put(port, wire)) {
        failed = errno != EPIPE;
        goto done;
    }
    int dimensions = getenv("BRIGHTON_DESKTOP_FRAMES") != NULL;
    if (dimensions && fwrite(dimensioned_magic, 1, sizeof(dimensioned_magic), wire) != sizeof(dimensioned_magic)) {
        failed = errno != EPIPE;
        goto done;
    }
    if (fflush(wire)) {
        failed = errno != EPIPE;
        goto done;
    }
    failed = run(&screen, token, wire, dimensions) != 0;
    if (failed) {
        if (brighton_session_error(token, error, sizeof(error))) error[0] = 0;
        fprintf(stderr, "Brighton: session or display failed%s%s\n", *error ? ": " : "", error);
    }

done:
    if (token && brighton_session_destroy(token)) {
        fprintf(stderr, "Brighton: could not flush the guest disk\n");
        failed = 1;
    }
    if (screen_close(&screen)) {
        fprintf(stderr, "Brighton: could not release the EGL display\n");
        failed = 1;
    }
    free(screen.pixels);
    free(screen.previous);
    if (fclose(wire) && errno != EPIPE) failed = 1;
    return failed;
}

#ifdef _WIN32
int wmain(int argc, wchar_t **wide) {
    if (argc != 4 && argc != 5) return desktop_main(argc, NULL);
    int error = _wputenv_s(L"BRIGHTON_DESKTOP_NETD", argc == 5 ? wide[4] : L"");
    if (error != 0) {
        fprintf(stderr, "Brighton network helper: %s\n", strerror(error));
        return 1;
    }
    char *args[5] = {0};
    int result = 1;
    for (int i = 1; i <= 3; i++) {
        int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[i], -1, NULL, 0, NULL, NULL);
        if (!count) goto done;
        args[i] = malloc((size_t)count);
        if (!args[i] || !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[i], -1,
                                             args[i], count, NULL, NULL))
            goto done;
    }
    result = desktop_main(argc, args);
    goto cleanup;

done:
    fprintf(stderr, "Brighton: could not convert the command line to UTF-8\n");
cleanup:
    for (int i = 1; i <= 3; i++) free(args[i]);
    return result;
}
#else
int main(int argc, char **argv) {
    return desktop_main(argc, argv);
}
#endif
