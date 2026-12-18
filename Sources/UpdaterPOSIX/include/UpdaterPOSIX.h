#pragma once
#include <sys/types.h>

enum { MU_CHANNEL = 3 };
// Returns an errno value. Only stdio and the explicitly mapped socket survive exec.
int mu_spawn(const char *executable, const char *argument, int socketFD, pid_t *child);
// Block for one process-exit event, returning zero on exit, ETIMEDOUT on timeout.
int mu_wait_exit(pid_t pid, int milliseconds);
