#include "UpdaterPOSIX.h"
#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <sys/event.h>
#include <unistd.h>

int mu_spawn(const char *executable, const char *argument, int socketFD, pid_t *child) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    int rc = posix_spawnattr_init(&attr);
    if (rc) return rc;
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) {
        posix_spawnattr_destroy(&attr);
        return rc;
    }
    rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    for (int fd = 0; !rc && fd <= STDERR_FILENO; fd++) {
        if (fcntl(fd, F_GETFD) >= 0)
            rc = posix_spawn_file_actions_addinherit_np(&actions, fd);
    }
    if (!rc && socketFD >= 0)
        rc = posix_spawn_file_actions_adddup2(&actions, socketFD, MU_CHANNEL);
    char *argv[] = {(char *)executable, (char *)argument, NULL};
    if (!rc) rc = posix_spawn(child, executable, &actions, &attr, argv, *_NSGetEnviron());
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    return rc;
}

int mu_wait_exit(pid_t pid, int milliseconds) {
    int queue = kqueue();
    if (queue < 0) return errno;
    struct kevent change, result;
    EV_SET(&change, pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
    struct timespec timeout = {milliseconds / 1000, (milliseconds % 1000) * 1000000L};
    int n = kevent(queue, &change, 1, &result, 1, &timeout);
    int rc = n < 0 ? errno : (n == 0 ? ETIMEDOUT : (result.flags & EV_ERROR ? (int)result.data : 0));
    close(queue);
    return rc == ESRCH ? 0 : rc;
}
