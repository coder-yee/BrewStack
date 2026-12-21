#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

// The app owns the guard. The guard is the sole parent and reaper of one
// foreground service. It can therefore stop it even if the app receives SIGKILL.
static int fail(const char *operation) {
    perror(operation);
    return 125;
}

// Keep this descriptor until the service has exited. The value is informational
// only. No PID from disk is ever used as a signal target.
static int lock_service(const char *path, pid_t owner) {
    int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) < 0) return -1;
    if (!S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
        info.st_nlink != 1 || (info.st_mode & 07777) != 0600) {
        errno = EPERM;
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) < 0 || ftruncate(fd, 0) < 0) return -1;
    return dprintf(fd, "%d\n", owner);
}

static int spawn_service(pid_t *child, char **argv, char **env, sigset_t *signals) {
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t actions;
    sigset_t empty;
    sigemptyset(&empty);
    int error = posix_spawnattr_init(&attr);
    if (error) return error;
    error = posix_spawn_file_actions_init(&actions);
    if (error) {
        posix_spawnattr_destroy(&attr);
        return error;
    }
    // Separate the server's process group so only the master receives a
    // forwarded signal. Nginx can inherit the HTTP/HTTPS listeners as fd 0/1.
    error = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT |
        POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP);
    if (!error) error = posix_spawnattr_setpgroup(&attr, 0);
    if (!error) error = posix_spawnattr_setsigdefault(&attr, signals);
    if (!error) error = posix_spawnattr_setsigmask(&attr, &empty);
    for (int fd = 0; fd <= STDERR_FILENO && !error; ++fd)
        error = posix_spawn_file_actions_addinherit_np(&actions, fd);
    if (!error) error = posix_spawn(child, argv[0], &actions, &attr, argv, env);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    return error;
}

int main(int argc, char **argv, char **env) {
    if (argc < 5 || getuid() == 0 || getuid() != geteuid() || getgid() != getegid() ||
        argv[4][0] != '/' || (argv[3][0] != '/' && strcmp(argv[3], "-"))) return 125;
    char *end;
    long owner = strtol(argv[1], &end, 10);
    if (*end || owner <= 1 || owner > INT_MAX || getppid() != owner) return 125;
    int shutdown;
    if (!strcmp(argv[2], "term")) shutdown = SIGTERM;
    else if (!strcmp(argv[2], "postgres")) shutdown = SIGINT;
    else if (!strcmp(argv[2], "php")) shutdown = SIGQUIT;
    else return 125;

    // Do not allow internal descriptors to occupy a missing standard stream.
    for (int fd = 0; fd <= STDERR_FILENO; ++fd)
        if (fcntl(fd, F_GETFD) < 0) return 125;
    int watched[] = {SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGCHLD};
    const size_t count = sizeof(watched) / sizeof(watched[0]);
    sigset_t signals;
    sigemptyset(&signals);
    for (size_t i = 0; i < count; ++i) sigaddset(&signals, watched[i]);
    if (sigprocmask(SIG_BLOCK, &signals, NULL) < 0 ||
        signal(SIGCHLD, SIG_DFL) == SIG_ERR) return fail("guard signals");

    int queue = kqueue();
    if (queue < 0) return fail("guard kqueue");
    struct kevent event;
    for (size_t i = 0; i < count; ++i) {
        EV_SET(&event, watched[i], EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
        if (kevent(queue, &event, 1, NULL, 0, NULL) < 0) return fail("guard watch signal");
    }
    EV_SET(&event, owner, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    // Where policy disallows monitoring a parent, check orphaning by getppid.
    int polling = kevent(queue, &event, 1, NULL, 0, NULL) < 0;
    if (strcmp(argv[3], "-") && lock_service(argv[3], (pid_t)owner) < 0)
        return fail("guard service lock");
    if (getppid() != owner) return 125;
    pid_t child;
    int error = spawn_service(&child, argv + 4, env, &signals);
    if (error) {
        errno = error;
        return fail("guard spawn");
    }
    close(STDIN_FILENO);
    close(STDOUT_FILENO);

    int stopping = 0;
    const struct timespec timeout = {0, 250000000};
    for (;;) {
        int status;
        pid_t result = waitpid(child, &status, WNOHANG);
        if (result == child)
            return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
        if (result < 0) {
            if (errno == EINTR) continue;
            return fail("guard wait");
        }
        if (!stopping && getppid() != owner) {
            kill(child, shutdown);
            stopping = 1;
        }
        int n = kevent(queue, NULL, 0, &event, 1, polling ? &timeout : NULL);
        if (n == 0 || (n < 0 && errno == EINTR)) continue;
        if (n < 0 || (event.flags & EV_ERROR)) {
            // Still own and reap the child if event monitoring fails.
            if (!stopping) kill(child, shutdown);
            do { result = waitpid(child, &status, 0); } while (result < 0 && errno == EINTR);
            return 125;
        }
        if (event.filter == EVFILT_PROC) {
            if (!stopping) kill(child, shutdown);
            stopping = 1;
        } else if (event.filter == EVFILT_SIGNAL && event.ident != SIGCHLD) {
            int sig = (int)event.ident;
            if (sig != SIGHUP || !stopping) kill(child, sig);
            if (sig != SIGHUP) stopping = 1;
        }
    }
}
