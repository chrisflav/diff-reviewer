/*
 * LD_PRELOAD shim for a sandbox with a pid namespace of its own but the machine's /proc, bound
 * read-only (diff-reviewer's `ProcMode.host`, where bubblewrap cannot mount a /proc). Lean finds
 * itself by `readlink("/proc/<getpid()>/exe")` (`lean_io_app_path`); `getpid()` is then the pid in
 * the sandbox's namespace, which names another process, or none, in the machine's /proc. The
 * caller's own `/proc/<pid>/exe` is read as `/proc/self/exe`, which the kernel resolves for the
 * reader whatever its namespace. Nothing else changes. It only makes things work: a process that
 * drops it breaks itself, and the pid namespace, not this, is what confines the sandbox.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef ssize_t (*readlink_fn)(const char *, char *, size_t);

ssize_t readlink(const char *restrict path, char *restrict buf, size_t len) {
  static readlink_fn real;
  char own[64];
  if (!real) real = (readlink_fn)dlsym(RTLD_NEXT, "readlink");
  snprintf(own, sizeof own, "/proc/%d/exe", (int)getpid());
  if (path && strcmp(path, own) == 0) path = "/proc/self/exe";
  return real(path, buf, len);
}