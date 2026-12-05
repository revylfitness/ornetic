// Supervises one sandboxed command, not a shell. The guardian lives outside the
// command's process group so it can drain that group even after the UI or
// worker dies.
#include <errno.h>
#include <libproc.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}
static uint64_t started(pid_t pid) {
  struct proc_bsdinfo b;
  if (pid <= 1 ||
      proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, sizeof b) != sizeof b)
    return 0;
  return b.pbi_start_tvsec * UINT64_C(1000000) + b.pbi_start_tvusec;
}
static int owned_group(pid_t group, uint64_t birth) {
  if (kill(-group, 0) != 0)
    return 0;
  // A surviving group retains the leader's ID. Never signal a subsequently
  // reused leader.
  uint64_t current = started(group);
  return current == 0 || current == birth;
}
static void stop_group(pid_t g, uint64_t birth) {
  if (!owned_group(g, birth))
    return;
  kill(-g, SIGTERM);
  double end = now() + 2;
  while (now() < end && owned_group(g, birth))
    usleep(10000);
  if (owned_group(g, birth))
    kill(-g, SIGKILL);
  // If the kernel cannot stop an owned writer yet, its guardian retains the
  // lock.
  while (owned_group(g, birth))
    usleep(20000);
}
int main(int argc, char **argv) {
  if (argc < 5 || strcmp(argv[2], "/usr/bin/sandbox-exec") ||
      getpgrp() != getpid())
    return 64;
  int seconds = atoi(argv[1]);
  if (seconds < 1 || seconds > 180)
    return 64;
  pid_t owner = getppid(), group = getpid();
  uint64_t birth = started(group), owner_birth = started(owner);
  if (!birth || !owner_birth)
    return 71;
  int life[2], ready[2];
  if (pipe(life) || pipe(ready))
    return 71;
  pid_t guardian = fork();
  if (guardian < 0)
    return 71;
  if (guardian == 0) {
    if (setpgid(0, 0) < 0)
      _exit(71);
    close(ready[0]);
    if (write(ready[1], "R", 1) != 1)
      _exit(71);
    close(ready[1]);
    close(life[1]);
    close(0);
    close(1);
    close(2);
    struct pollfd p = {life[0], POLLIN | POLLHUP, 0};
    double end = now() + seconds;
    for (;;) {
      int rv = poll(&p, 1, 100);
      if (rv > 0 || (rv < 0 && errno != EINTR) || getppid() != group ||
          started(owner) != owner_birth || now() > end)
        break;
    }
    stop_group(group, birth);
    close(life[0]);
    _exit(0);
  }
  close(ready[1]);
  char ack = 0;
  ssize_t n;
  do {
    n = read(ready[0], &ack, 1);
  } while (n < 0 && errno == EINTR);
  close(ready[0]);
  if (n != 1 || ack != 'R')
    return 71;
  close(life[0]);
  pid_t target = fork();
  if (target == 0) {
    close(life[1]);
    struct rlimit cap = {256UL * 1024 * 1024, 256UL * 1024 * 1024};
    if (setrlimit(RLIMIT_FSIZE, &cap) != 0)
      _exit(71);
    execv(argv[2], argv + 2);
    _exit(70);
  }
  if (target < 0) {
    close(life[1]);
    return 71;
  }
  int status = 0;
  for (;;) {
    pid_t x = waitpid(-1, &status, 0);
    if (x == target)
      break;
    if (x == guardian) {
      stop_group(group, birth);
      _exit(70);
    }
    if (x < 0 && errno != EINTR)
      _exit(70);
  }
  // Only this worker has the pipe's writer. On exit, the guardian stops any
  // remaining Git descendants and retains its inherited lock until they drain.
  return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
