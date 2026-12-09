/* runs apt's http or https method and ends a transfer that has stopped. apt 0.7 waits forever on
   some dead servers: repo666.ultrasn0w.com answers with a gzip error page and the refresh of every
   source stalls, with nothing for Cydia to report. the apt method protocol is relayed unchanged.
   when requests are outstanding and neither the method nor any destination file has moved for
   BRIGHTON_APT_IDLE_SECONDS, the method is killed, its outstanding requests get a 400 failure and a
   fresh method takes over, so one dead source costs one error line */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach/mach_time.h>
#endif

#ifndef BRIGHTON_APT_REAL_DIR
#define BRIGHTON_APT_REAL_DIR "/usr/lib/apt/methods"
#endif
#ifndef BRIGHTON_APT_IDLE_SECONDS
#define BRIGHTON_APT_IDLE_SECONDS 30
#endif
#define PENDING_MAX 64
#define MESSAGE_MAX 8192
#define FIELD_MAX 1024
#define RESPAWN_MAX 32

typedef struct {
    char uri[FIELD_MAX];
    char filename[FIELD_MAX];
    off_t size;
} pending_request;

/* one direction of the protocol: messages end with an empty line */
typedef struct {
    char data[MESSAGE_MAX];
    size_t length;
    int lost; /* a message too long to track: the relay still copies bytes, the watchdog stops */
} message_stream;

static pending_request pending[PENDING_MAX];
static size_t pending_count;
static uint64_t activity_ms;
static pid_t child = -1;
static int child_in = -1, child_out = -1;
static char real_path[256];
static char configuration[MESSAGE_MAX];
static size_t configuration_length;
static int swallow_capabilities;
static int watchdog_lost;

static uint64_t now_ms(void) {
#if defined(__APPLE__)
    static mach_timebase_info_data_t base;
    if (!base.denom) mach_timebase_info(&base);
    return mach_absolute_time() * base.numer / base.denom / 1000000u;
#else
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000u + (uint64_t)now.tv_nsec / 1000000u;
#endif
}

static int write_all(int fd, const char *bytes, size_t length) {
    while (length) {
        ssize_t written = write(fd, bytes, length);
        if (written < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        bytes += written;
        length -= (size_t)written;
    }
    return 0;
}

static int spawn_method(void) {
    int to_child[2], from_child[2];
    if (pipe(to_child) != 0) return -1;
    if (pipe(from_child) != 0) {
        close(to_child[0]);
        close(to_child[1]);
        return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(to_child[0]); close(to_child[1]); close(from_child[0]); close(from_child[1]);
        return -1;
    }
    if (pid == 0) {
        dup2(to_child[0], 0);
        dup2(from_child[1], 1);
        close(to_child[0]); close(to_child[1]); close(from_child[0]); close(from_child[1]);
        execl(real_path, real_path, (char *)NULL);
        fprintf(stderr, "brighton_aptwrap: cannot run %s: %s\n", real_path, strerror(errno));
        _exit(127);
    }
    close(to_child[0]);
    close(from_child[1]);
    child = pid;
    child_in = to_child[1];
    child_out = from_child[0];
    return 0;
}

static void reap_child(void) {
    if (child_in >= 0) close(child_in);
    if (child_out >= 0) close(child_out);
    child_in = child_out = -1;
    if (child > 0) while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    child = -1;
}

/* the value of "Name: value" inside one message, copied into out */
static int field(const char *message, const char *name, char *out, size_t capacity) {
    size_t name_length = strlen(name);
    for (const char *line = message; line && *line; ) {
        const char *end = strchr(line, '\n');
        size_t length = end ? (size_t)(end - line) : strlen(line);
        if (length > name_length + 1 && strncmp(line, name, name_length) == 0 && line[name_length] == ':') {
            const char *value = line + name_length + 1;
            while (*value == ' ' && (size_t)(value - line) < length) ++value;
            size_t value_length = length - (size_t)(value - line);
            if (value_length >= capacity) return -1;
            memcpy(out, value, value_length);
            out[value_length] = '\0';
            return 0;
        }
        line = end ? end + 1 : NULL;
    }
    return -1;
}

static void forget(const char *uri) {
    for (size_t i = 0; i < pending_count; ++i) {
        if (strcmp(pending[i].uri, uri) != 0) continue;
        pending[i] = pending[--pending_count];
        return;
    }
}

/* one complete message from apt */
static void from_apt(const char *message, size_t length) {
    if (strncmp(message, "601 ", 4) == 0 && !configuration_length && length < sizeof configuration) {
        memcpy(configuration, message, length);
        configuration_length = length;
    }
    if (strncmp(message, "600 ", 4) != 0) return;
    pending_request request;
    memset(&request, 0, sizeof request);
    if (field(message, "URI", request.uri, sizeof request.uri) != 0 ||
        field(message, "Filename", request.filename, sizeof request.filename) != 0 || pending_count == PENDING_MAX) {
        /* a request that cannot be tracked would be killed unseen, so tracking ends */
        watchdog_lost = 1;
        return;
    }
    struct stat info;
    request.size = stat(request.filename, &info) == 0 ? info.st_size : 0;
    if (!pending_count) activity_ms = now_ms();
    pending[pending_count++] = request;
}

/* one complete message from the method; returns 0 when it must not reach apt */
static int from_method(const char *message) {
    activity_ms = now_ms();
    if (swallow_capabilities && strncmp(message, "100 ", 4) == 0) {
        swallow_capabilities = 0;
        return 0;
    }
    char uri[FIELD_MAX];
    /* done, failed or redirected: apt asks again for a redirect itself */
    if ((strncmp(message, "201 ", 4) == 0 || strncmp(message, "400 ", 4) == 0 || strncmp(message, "103 ", 4) == 0) &&
        field(message, "URI", uri, sizeof uri) == 0)
        forget(uri);
    return 1;
}

/* bytes from apt go to the method at once, they are only read for requests */
static void watch_apt(message_stream *stream, const char *bytes, size_t length) {
    for (size_t i = 0; i < length && !stream->lost; ++i) {
        if (stream->length + 1 >= sizeof stream->data) {
            stream->lost = 1;
            watchdog_lost = 1;
            break;
        }
        stream->data[stream->length++] = bytes[i];
        if (stream->length >= 2 && stream->data[stream->length - 1] == '\n' && stream->data[stream->length - 2] == '\n') {
            stream->data[stream->length] = '\0';
            from_apt(stream->data, stream->length);
            stream->length = 0;
        }
    }
}

/* the method's messages reach apt whole, so one can be withheld. a message too long to track ends
   the watching and the rest is copied as it comes */
static int relay_method(message_stream *stream, const char *bytes, size_t length) {
    for (size_t i = 0; i < length; ++i) {
        if (stream->lost) return write_all(1, bytes + i, length - i);
        if (stream->length + 1 >= sizeof stream->data) {
            stream->lost = 1;
            watchdog_lost = 1;
            if (write_all(1, stream->data, stream->length) != 0) return -1;
            stream->length = 0;
            return write_all(1, bytes + i, length - i);
        }
        stream->data[stream->length++] = bytes[i];
        if (stream->length >= 2 && stream->data[stream->length - 1] == '\n' && stream->data[stream->length - 2] == '\n') {
            stream->data[stream->length] = '\0';
            if (from_method(stream->data) && write_all(1, stream->data, stream->length) != 0) return -1;
            stream->length = 0;
        }
    }
    return 0;
}

static void check_progress(void) {
    for (size_t i = 0; i < pending_count; ++i) {
        struct stat info;
        if (stat(pending[i].filename, &info) == 0 && info.st_size != pending[i].size) {
            pending[i].size = info.st_size;
            activity_ms = now_ms();
        }
    }
}

/* the method stopped: every outstanding request fails, and a new method takes over */
static int replace_method(unsigned *respawns, const message_stream *from_apt_stream, message_stream *from_method_stream) {
    kill(child, SIGKILL);
    reap_child();
    for (size_t i = 0; i < pending_count; ++i) {
        char message[2 * FIELD_MAX + 128];
        int length = snprintf(message, sizeof message, "400 URI Failure\nURI: %s\nMessage: no data for %d seconds\n\n",
                              pending[i].uri, BRIGHTON_APT_IDLE_SECONDS);
        if (length > 0 && write_all(1, message, (size_t)length) != 0) return -1;
    }
    pending_count = 0;
    from_method_stream->length = 0;
    if (++*respawns > RESPAWN_MAX || spawn_method() != 0) return -1;
    swallow_capabilities = 1;
    if (configuration_length && write_all(child_in, configuration, configuration_length) != 0) return -1;
    /* a request apt was in the middle of sending when the method was killed */
    return from_apt_stream->length && write_all(child_in, from_apt_stream->data, from_apt_stream->length) != 0 ? -1 : 0;
}

int main(int argc, char **argv) {
    (void)argc;
    const char *name = strrchr(argv[0], '/');
    name = name ? name + 1 : argv[0];
    if (strcmp(name, "http") != 0 && strcmp(name, "https") != 0) {
        fprintf(stderr, "brighton_aptwrap: run it as http or https\n");
        return 100;
    }
    snprintf(real_path, sizeof real_path, "%s/%s", BRIGHTON_APT_REAL_DIR, name);
    signal(SIGPIPE, SIG_IGN);
    if (spawn_method() != 0) {
        fprintf(stderr, "brighton_aptwrap: cannot start %s\n", real_path);
        return 100;
    }
    message_stream from_apt_stream, from_method_stream;
    memset(&from_apt_stream, 0, sizeof from_apt_stream);
    memset(&from_method_stream, 0, sizeof from_method_stream);
    int apt_open = 1;
    unsigned respawns = 0;
    char buffer[4096];
    for (;;) {
        struct pollfd fds[2] = { { apt_open ? 0 : -1, POLLIN, 0 }, { child_out, POLLIN, 0 } };
        if (poll(fds, 2, 1000) < 0 && errno != EINTR) return 100;
        if (fds[0].revents & (POLLIN | POLLHUP)) {
            ssize_t count = read(0, buffer, sizeof buffer);
            if (count > 0) {
                watch_apt(&from_apt_stream, buffer, (size_t)count);
                /* a dead method shows as eof on its output, handled below */
                (void)write_all(child_in, buffer, (size_t)count);
            } else if (count == 0 || errno != EINTR) {
                apt_open = 0;
                close(child_in);
                child_in = -1;
            }
        }
        if (fds[1].revents & (POLLIN | POLLHUP)) {
            ssize_t count = read(child_out, buffer, sizeof buffer);
            if (count > 0) {
                if (relay_method(&from_method_stream, buffer, (size_t)count) != 0) return 100;
            } else if (count == 0 || errno != EINTR) {
                int status = 0;
                close(child_out);
                child_out = -1;
                if (child_in >= 0) close(child_in);
                child_in = -1;
                while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
                child = -1;
                return WIFEXITED(status) ? WEXITSTATUS(status) : 100;
            }
        }
        if (watchdog_lost || !pending_count) continue;
        check_progress();
        if (now_ms() - activity_ms >= (uint64_t)BRIGHTON_APT_IDLE_SECONDS * 1000u &&
            replace_method(&respawns, &from_apt_stream, &from_method_stream) != 0) return 100;
    }
}
