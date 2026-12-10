// One local PTY. The parent application owns both ends of the helper's IPC.
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <locale.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <util.h>
#include <wchar.h>
#include <xlocale.h>

enum { headerSize = 5, maxPayload = 16384, maxTitle = 255, titleIntervalMilliseconds = 100,
       shellGraceMilliseconds = 200, jobGraceMilliseconds = 1000 };
static volatile sig_atomic_t stopping;

struct buffer {
    uint8_t bytes[headerSize + maxPayload];
    size_t length, offset;
};

struct terminal {
    pid_t pid;
    int master;
    dev_t slaveDevice;
    int execStatus;
    bool execFailed;
};

struct title {
    uint64_t nextCheck;
    char observed[maxTitle + 1];
    char announced[maxTitle + 1];
};

static void stop(int signalNumber) {
    (void) signalNumber;
    stopping = 1;
}

static bool nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static bool temporaryError(void) {
    return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR;
}

static size_t payloadLength(const struct buffer *frame) {
    uint32_t encoded;
    memcpy(&encoded, frame->bytes + 1, sizeof(encoded));
    return ntohl(encoded);
}

static void frameHeader(struct buffer *frame, char opcode, size_t length) {
    uint32_t encoded = htonl((uint32_t)length);
    frame->bytes[0] = (uint8_t)opcode;
    memcpy(frame->bytes + 1, &encoded, sizeof(encoded));
    frame->length = headerSize + length;
    frame->offset = 0;
}

static bool writePending(int fd, struct buffer *pending) {
    ssize_t n = write(fd, pending->bytes + pending->offset, pending->length - pending->offset);
    if (n < 0) return temporaryError();
    if (n == 0) return false;
    pending->offset += (size_t)n;
    if (pending->offset == pending->length) pending->offset = pending->length = 0;
    return true;
}

static bool validSize(const uint8_t *payload, size_t length, struct winsize *size) {
    if (length != 4 && length != 8) return false;
    size->ws_col = ((unsigned)payload[0] << 8) | payload[1];
    size->ws_row = ((unsigned)payload[2] << 8) | payload[3];
    if (length == 8) {
        size->ws_xpixel = ((unsigned)payload[4] << 8) | payload[5];
        size->ws_ypixel = ((unsigned)payload[6] << 8) | payload[7];
        if (!size->ws_xpixel || !size->ws_ypixel) return false;
    }
    return size->ws_col >= 1 && size->ws_col <= 500 && size->ws_row >= 1 && size->ws_row <= 300;
}

static _Noreturn void reportExecFailure(int status, const char *operation) {
    int error = errno;
    uint8_t failed = 1;
    while (write(status, &failed, sizeof(failed)) < 0 && errno == EINTR) {}
    errno = error;
    perror(operation);
    _exit(127);
}

static bool startTerminal(struct terminal *terminal, struct winsize *size) {
    int status[2];
    if (pipe(status) < 0) return false;
    // A successful exec closes the writer before the shell can produce output or exit.
    if (fcntl(status[1], F_SETFD, FD_CLOEXEC) < 0) {
        close(status[0]);
        close(status[1]);
        return false;
    }
    char name[1024];
    pid_t child = forkpty(&terminal->master, name, NULL, size);
    if (child == -1) {
        close(status[0]);
        close(status[1]);
        return false;
    }
    if (child == 0) {
        // forkpty has already replaced any standard descriptor with the slave.
        if (status[0] > STDERR_FILENO) close(status[0]);
        signal(SIGINT, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        // Erase in canonical mode then removes a whole UTF-8 character.
        struct termios attributes;
        if (tcgetattr(STDIN_FILENO, &attributes) == 0) {
            attributes.c_iflag |= IUTF8;
            tcsetattr(STDIN_FILENO, TCSANOW, &attributes);
        }
        const char *shell = getenv("SHELL");
        struct passwd *account = getpwuid(getuid());
        if (!shell || shell[0] != '/') {
            shell = account && account->pw_shell[0] == '/' ? account->pw_shell : "/bin/zsh";
            setenv("SHELL", shell, 1);
        }
        if (account) setenv("HOME", account->pw_dir, 0);
        const char *sixel = getenv("JIKA_SIXEL_TTY");
        setenv("TERM", sixel && strcmp(sixel, "1") == 0 ? "jika-sixel" : "xterm-256color", 1);
        unsetenv("JIKA_SIXEL_TTY");
        // A login shell reads the user's login environment even when JIKA
        // was launched by Finder. Its current directory comes from the parent.
        char *loginName;
        if (asprintf(&loginName, "-%s", strrchr(shell, '/') + 1) < 0) {
            reportExecFailure(status[1], "JIKA: prepare shell");
        }
        execl(shell, loginName, "-i", (char *)NULL);
        reportExecFailure(status[1], "JIKA: exec shell");
    }
    close(status[1]);
    terminal->execStatus = status[0];
    terminal->pid = child;
    struct stat st;
    if (stat(name, &st) == 0) terminal->slaveDevice = st.st_rdev;
    return nonblocking(terminal->master);
}

static bool readExecStatus(struct terminal *terminal) {
    uint8_t failed;
    ssize_t length = read(terminal->execStatus, &failed, sizeof(failed));
    if (length < 0) return errno == EINTR;
    terminal->execFailed = length != 0;
    close(terminal->execStatus);
    terminal->execStatus = -1;
    return true;
}

// Include background process groups attached to this PTY, e.g. a suspended CLI.
// The session id additionally protects a newly reused tty number. Keep the child
// waitable until cleanup so its PID cannot be reused during these checks.
static pid_t *terminalJobs(const struct terminal *terminal, size_t *count) {
    *count = 0;
    if (terminal->slaveDevice == (dev_t)-1) return NULL;
    int bytes = proc_listpids(PROC_TTY_ONLY, (uint32_t)terminal->slaveDevice, NULL, 0);
    if (bytes <= 0 || bytes > 1024 * 1024) return NULL;
    int capacity = bytes + (int)(32 * sizeof(pid_t));
    pid_t *jobs = malloc((size_t)capacity);
    if (jobs) {
        bytes = proc_listpids(PROC_TTY_ONLY, (uint32_t)terminal->slaveDevice, jobs, capacity);
        if (bytes > 0) *count = (size_t)bytes / sizeof(pid_t);
    }
    return jobs;
}

static bool processBasename(pid_t pid, locale_t utf8, char name[maxTitle + 1]) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    if (proc_pidpath(pid, path, sizeof(path)) <= 0 && proc_name(pid, path, sizeof(path)) <= 0) return false;
    path[sizeof(path) - 1] = '\0';
    const char *separator = strrchr(path, '/');
    const char *basename = separator ? separator + 1 : path;
    size_t length = strnlen(basename, maxTitle + 1);
    if (length == 0 || length > maxTitle) return false;
    for (size_t i = 0; i < length; i++) {
        unsigned char byte = (unsigned char)basename[i];
        if (byte < 0x20 || byte == 0x7f) return false;
    }
    mbstate_t state = {0};
    const char *input = basename;
    if (mbsrtowcs_l(NULL, &input, 0, &state, utf8) == (size_t)-1) return false;
    memcpy(name, basename, length + 1);
    return true;
}

static bool foregroundMember(const struct terminal *terminal, pid_t group, pid_t pid,
                             locale_t utf8, char name[maxTitle + 1]) {
    if (pid <= 1 || getsid(pid) != terminal->pid) return false;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
        info.pbi_status == SZOMB || info.pbi_pgid != (uint32_t)group ||
        (terminal->slaveDevice != (dev_t)-1 && info.e_tdev != (uint32_t)terminal->slaveDevice)) return false;
    // The candidate may have exited between querying its identity and name.
    return processBasename(pid, utf8, name) && getsid(pid) == terminal->pid;
}

static void observeTitle(const struct terminal *terminal, struct title *title, locale_t utf8) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
    if (now < title->nextCheck) return;
    title->nextCheck = now + titleIntervalMilliseconds;

    title->observed[0] = '\0';
    pid_t foreground = tcgetpgrp(terminal->master);
    if (foreground <= 1) return;
    char name[maxTitle + 1] = {0};
    if (!foregroundMember(terminal, foreground, foreground, utf8, name)) {
        // A pipeline can outlive its group leader. Only consider other live
        // members of this session's foreground group on the same PTY.
        size_t count;
        pid_t *jobs = terminalJobs(terminal, &count);
        pid_t representative = 0;
        for (size_t i = 0; i < count; i++) {
            pid_t pid = jobs[i];
            if (pid != foreground && (representative == 0 || pid < representative) &&
                foregroundMember(terminal, foreground, pid, utf8, name)) representative = pid;
        }
        free(jobs);
        if (representative == 0) return;
    }
    if (tcgetpgrp(terminal->master) != foreground) return;
    strcpy(title->observed, name);
}

static void signalJobs(const struct terminal *terminal, const pid_t *jobs, size_t count, int sig) {
    for (size_t i = 0; i < count; i++) {
        if (jobs[i] > 1 && getsid(jobs[i]) == terminal->pid) kill(jobs[i], sig);
    }
}

static bool childExited(pid_t pid) {
    siginfo_t info = {0};
    return pid > 0 && waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid;
}

// Whether a job from the snapshot, other than the shell, is still running in
// this session. An exited job can remain as a zombie until it is reaped.
static bool sessionAlive(const struct terminal *terminal, const pid_t *jobs, size_t count) {
    for (size_t i = 0; i < count; i++) {
        struct proc_bsdinfo info;
        if (jobs[i] <= 1 || jobs[i] == terminal->pid || getsid(jobs[i]) != terminal->pid) continue;
        if (proc_pidinfo(jobs[i], PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
            info.pbi_status != SZOMB) return true;
    }
    return false;
}

static void cleanupTerminal(struct terminal *terminal) {
    if (terminal->execStatus >= 0) close(terminal->execStatus);
    if (terminal->pid <= 0) return;
    size_t jobCount;
    pid_t *jobs = terminalJobs(terminal, &jobCount);
    // Snapshot while the session leader still owns the tty. Once it exits the
    // kernel detaches the tty from jobs that happened to ignore the hangup.
    pid_t foreground = tcgetpgrp(terminal->master);
    if (foreground > 1 && getsid(foreground) == terminal->pid) kill(-foreground, SIGHUP);
    signalJobs(terminal, jobs, jobCount, SIGHUP);
    kill(terminal->pid, SIGHUP);
    // Give normal shells a chance to flush history and exit, and their jobs up
    // to a second to finish a hangup handler. The shell's own limit stays short:
    // with output left unread it cannot finish exiting until the master closes.
    // SIGKILL is limited to jobs still attached to this specific session if
    // they ignore SIGHUP.
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000, waited = 0;
    while (waited < jobGraceMilliseconds &&
           ((waited < shellGraceMilliseconds && !childExited(terminal->pid)) || sessionAlive(terminal, jobs, jobCount))) {
        usleep(10000);
        waited = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000 - start;
    }
    if (foreground > 1 && getsid(foreground) == terminal->pid) kill(-foreground, SIGKILL);
    signalJobs(terminal, jobs, jobCount, SIGKILL);
    free(jobs);
    // Collect any processes attached between the snapshot and the hangup.
    jobs = terminalJobs(terminal, &jobCount);
    signalJobs(terminal, jobs, jobCount, SIGKILL);
    free(jobs);
    kill(terminal->pid, SIGKILL);
    close(terminal->master);
    while (waitpid(terminal->pid, NULL, 0) < 0 && errno == EINTR) {}
}

enum phase { awaitingOpen, running, finishing };

static bool handleFrame(struct buffer *frame, enum phase *phase, struct terminal *terminal) {
    size_t length = payloadLength(frame);
    const uint8_t *payload = frame->bytes + headerSize;
    struct winsize size = {0};
    switch (frame->bytes[0]) {
    case 'O':
        if (*phase != awaitingOpen || !validSize(payload, length, &size)) return false;
        if (!startTerminal(terminal, &size)) return false;
        *phase = running;
        break;
    case 'R':
        if (*phase != running || !validSize(payload, length, &size)) return false;
        if (ioctl(terminal->master, TIOCSWINSZ, &size) < 0) return false;
        break;
    case 'I':
        if (*phase != running || length == 0) return false;
        frame->offset = headerSize; // write the payload to the PTY, then reuse frame
        return true;
    default:
        return false;
    }
    frame->offset = frame->length = 0;
    return true;
}

static bool readFrame(struct buffer *frame, enum phase *phase, struct terminal *terminal, bool *eof) {
    size_t goal = headerSize;
    if (frame->length >= headerSize) goal += payloadLength(frame);
    ssize_t n = read(STDIN_FILENO, frame->bytes + frame->length, goal - frame->length);
    if (n < 0) return temporaryError();
    if (n == 0) { *eof = true; return false; }
    frame->length += (size_t)n;
    if (frame->length < headerSize) return true;
    size_t length = payloadLength(frame);
    if (length > maxPayload) return false;
    if (frame->length != headerSize + length) return true;
    return handleFrame(frame, phase, terminal);
}

static int relay(void) {
    enum phase phase = awaitingOpen;
    struct terminal terminal = {.pid = -1, .master = -1, .slaveDevice = (dev_t)-1, .execStatus = -1};
    struct buffer incoming = {0}, outgoing = {0};
    struct title title = {0};
    locale_t utf8 = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", NULL);
    bool clean = false;

    while (!stopping) {
        bool acceptsInput = terminal.execStatus < 0 && !terminal.execFailed;
        bool pendingInput = acceptsInput && incoming.offset != 0;
        bool pendingOutput = outgoing.length != 0;
        struct pollfd fds[] = {
            {.fd = STDIN_FILENO, .events = (short)(acceptsInput && !pendingInput && phase != finishing ? POLLIN : 0)},
            {.fd = STDOUT_FILENO, .events = (short)(pendingOutput ? POLLOUT : 0)},
            {.fd = phase == running ? terminal.master : -1,
             .events = (short)((pendingInput ? POLLOUT : 0) | (pendingOutput ? 0 : POLLIN))},
            {.fd = terminal.execStatus, .events = POLLIN}
        };
        int ready = poll(fds, 4, phase == running ? titleIntervalMilliseconds : 1000);
        if (ready < 0) { if (errno == EINTR) continue; break; }
        if ((fds[0].revents | fds[1].revents) & (POLLERR | POLLHUP | POLLNVAL)) { clean = true; break; }
        if ((fds[1].revents & POLLOUT) && !writePending(STDOUT_FILENO, &outgoing)) break;
        if (phase == finishing && !outgoing.length) { clean = true; break; }
        if (fds[3].revents && !readExecStatus(&terminal)) break;
        if (terminal.execStatus < 0 && !terminal.execFailed) {
            if ((fds[0].revents & POLLIN) && !readFrame(&incoming, &phase, &terminal, &clean)) break;
            if ((fds[2].revents & POLLOUT) && !writePending(terminal.master, &incoming)) break;
        }

        // Read all bytes that preceded shell exit before reporting the end. Some
        // children may retain the slave fd after the interactive shell exits.
        bool exited = childExited(terminal.pid);
        if (phase == running && !exited && terminal.execStatus < 0 && !terminal.execFailed && utf8) {
            observeTitle(&terminal, &title, utf8);
            if (!outgoing.length && title.observed[0] && strcmp(title.observed, title.announced) != 0) {
                size_t length = strlen(title.observed);
                frameHeader(&outgoing, 'T', length);
                memcpy(outgoing.bytes + headerSize, title.observed, length);
                memcpy(title.announced, title.observed, length + 1);
            }
        }
        if (phase == running && !outgoing.length && (exited || (fds[2].revents & (POLLIN | POLLHUP | POLLERR)))) {
            ssize_t n = read(terminal.master, outgoing.bytes + headerSize, maxPayload);
            if (n > 0) {
                frameHeader(&outgoing, 'D', (size_t)n);
            } else if (n == 0 || (n < 0 && (errno == EIO || (exited && errno == EAGAIN)))) {
                // Delivery of the PTY's startup diagnostic precedes unframed EOF.
                if (terminal.execStatus >= 0) continue;
                if (terminal.execFailed) break;
                frameHeader(&outgoing, 'E', 0);
                phase = finishing;
            } else if (!temporaryError()) break;
        }
    }
    cleanupTerminal(&terminal);
    if (utf8) freelocale(utf8);
    return clean || stopping ? 0 : 1;
}

int main(void) {
    struct sigaction action = {.sa_handler = stop};
    sigemptyset(&action.sa_mask);
    sigaction(SIGHUP, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    signal(SIGPIPE, SIG_IGN);
    if (!nonblocking(STDIN_FILENO) || !nonblocking(STDOUT_FILENO)) return 1;
    return relay();
}
