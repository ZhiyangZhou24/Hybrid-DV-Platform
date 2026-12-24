/* Resolve an absolute executable QEMU path for standalone transport tests.
 * Explicit QEMU_BIN wins; relative values are canonicalized against cwd.
 * Without QEMU_BIN, resolve ../../build/qemu/build/qemu-system-aarch64
 * relative to the test executable (not the caller's cwd), preserving the
 * reproducible workspace layout while failing immediately if unavailable. */
#ifndef TEST_QEMU_BIN_H
#define TEST_QEMU_BIN_H

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int resolve_qemu_bin(char *out, size_t outsz)
{
    const char *env = getenv("QEMU_BIN");
    char candidate[PATH_MAX];
    char resolved[PATH_MAX];

    if (env && env[0]) {
        if (!realpath(env, resolved)) {
            fprintf(stderr, "ERROR: QEMU_BIN does not resolve to an absolute path: %s\n", env);
            return -1;
        }
        if (access(resolved, X_OK) != 0) {
            fprintf(stderr, "ERROR: QEMU_BIN is not executable: %s\n", resolved);
            return -1;
        }
        if (snprintf(out, outsz, "%s", resolved) >= (int)outsz) return -1;
        return 0;
    }

    ssize_t n = readlink("/proc/self/exe", resolved, sizeof(resolved) - 1);
    if (n <= 0 || n >= (ssize_t)sizeof(resolved)) {
        fprintf(stderr, "ERROR: cannot resolve test executable to locate QEMU_BIN; set QEMU_BIN to an absolute path\n");
        return -1;
    }
    resolved[n] = '\0';
    char *slash = strrchr(resolved, '/');
    if (!slash) {
        fprintf(stderr, "ERROR: invalid executable path; set QEMU_BIN to an absolute path\n");
        return -1;
    }
    *slash = '\0';
    if (snprintf(candidate, sizeof(candidate), "%s/../../build/qemu/build/qemu-system-aarch64", resolved) >= (int)sizeof(candidate)) {
        fprintf(stderr, "ERROR: QEMU path too long; set QEMU_BIN to an absolute path\n");
        return -1;
    }
    if (!realpath(candidate, resolved)) {
        fprintf(stderr, "ERROR: QEMU_BIN unset and default QEMU not found at %s; build QEMU or set QEMU_BIN to an absolute path\n", candidate);
        return -1;
    }
    if (access(resolved, X_OK) != 0) {
        fprintf(stderr, "ERROR: QEMU is not executable: %s\n", resolved);
        return -1;
    }
    if (snprintf(out, outsz, "%s", resolved) >= (int)outsz) return -1;
    return 0;
}

#endif
