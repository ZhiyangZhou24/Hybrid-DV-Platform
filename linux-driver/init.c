/* Minimal static initramfs init for P0-G Linux dmaengine/dmatest tests. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <errno.h>
#include <sys/utsname.h>
#include <termios.h>
#include <ctype.h>
#include <sys/types.h>

static int failed;
static char fail_reason[512];

static void set_fail(const char *fmt, ...) {
    va_list ap;
    if (failed)
        return;
    failed = 1;
    va_start(ap, fmt);
    vsnprintf(fail_reason, sizeof(fail_reason), fmt, ap);
    va_end(ap);
    printf("[VCORE_LINUX_INIT] FAIL: %s\n", fail_reason);
}

static void mount_ok(const char *src, const char *tgt, const char *fstype) {
    if (mount(src, tgt, fstype, 0, NULL) != 0)
        printf("[VCORE_LINUX_INIT] mount %s failed: %s\n", tgt, strerror(errno));
}

static int read_trim(const char *path, char *buf, size_t size) {
    int fd;
    ssize_t n;

    if (size < 2)
        return -1;
    fd = open(path, O_RDONLY);
    if (fd < 0)
        return -1;
    n = read(fd, buf, size - 1);
    close(fd);
    if (n <= 0)
        return -1;
    buf[n] = 0;
    buf[strcspn(buf, "\r\n")] = 0;
    return (int)strlen(buf);
}

static int load_module(const char *path, const char *params) {
    int fd, ret;

    fd = open(path, O_RDONLY);
    if (fd < 0) {
        printf("[VCORE_LINUX_INIT] open %s failed: %s\n", path, strerror(errno));
        return -1;
    }
    errno = 0;
    ret = (int)syscall(SYS_finit_module, fd, params ? params : "", 0);
    close(fd);
    printf("[VCORE_LINUX_INIT] finit_module %s params=\"%s\" ret=%d errno=%d (%s)\n",
           path, params ? params : "", ret, errno, strerror(errno));
    return ret;
}

static int driver_bound(void) {
    return access("/sys/bus/platform/drivers/vcore-opentitan-dma/e000000.vcore_dma",
                  F_OK) == 0;
}

static int wait_dmatest_done(void) {
    char buf[32];
    int i;

    for (i = 0; i < 1200; i++) {
        int fd = open("/sys/module/dmatest/parameters/run", O_RDONLY);
        if (fd >= 0) {
            ssize_t n = read(fd, buf, sizeof(buf) - 1);
            close(fd);
            if (n > 0) {
                buf[n] = 0;
                if (buf[0] == 'N' || buf[0] == '0') {
                    buf[strcspn(buf, "\r\n")] = 0;
                    printf("[VCORE_LINUX_INIT] dmatest finished (run=%s)\n", buf);
                    return 0;
                }
            }
        } else {
            printf("[VCORE_LINUX_INIT] dmatest run sysfs missing\n");
            return -1;
        }
        usleep(100000);
    }
    printf("[VCORE_LINUX_INIT] dmatest wait timeout\n");
    return -1;
}

static void print_latency_stats(void) {
    char buf[1024];
    if (read_trim("/sys/devices/platform/e000000.vcore_dma/latency_stats",
                  buf, sizeof(buf)) > 0)
        printf("[VCORE_LINUX_INIT] latency_stats: %s\n", buf);
}

static void run_dmatest_if_present(void) {
    char pbuf[256];
    const char *params = "iterations=8 test_buf_size=4096 timeout=5000 verbose=1 run=1";

    if (failed || access("/dmatest.ko", R_OK) != 0)
        return;
    if (read_trim("/dmatest.params", pbuf, sizeof(pbuf)) > 0 && pbuf[0])
        params = pbuf;
    if (load_module("/dmatest.ko", params) != 0) {
        set_fail("load dmatest failed");
        return;
    }
    if (wait_dmatest_done() != 0) {
        set_fail("dmatest did not finish");
        return;
    }
}

static void run_test_module_if_present(void) {
    char pbuf[256];
    const char *params = "";

    if (failed || access("/vcore_dma_test.ko", R_OK) != 0)
        return;
    if (read_trim("/vcore_dma_test.params", pbuf, sizeof(pbuf)) > 0)
        params = pbuf;
    if (load_module("/vcore_dma_test.ko", params) != 0) {
        set_fail("vcore_dma_test module failed");
        return;
    }
    printf("[VCORE_LINUX_INIT] vcore_dma_test module loaded\n");
}

static void drain_and_poweroff(void) {
    int ttyfd, is_tty;
    int r_stdout, e_stdout, r_tty = -2, e_tty = 0;

    fflush(stdout);
    fflush(stderr);
    is_tty = isatty(STDOUT_FILENO);
    errno = 0;
    r_stdout = tcdrain(STDOUT_FILENO);
    e_stdout = errno;
    ttyfd = open("/dev/ttyAMA0", O_WRONLY | O_NOCTTY);
    if (ttyfd >= 0) {
        errno = 0;
        r_tty = tcdrain(ttyfd);
        e_tty = errno;
    }
    printf("[VCORE_LINUX_INIT] uart_drain stdout_isatty=%d fd1_tcdrain=%d errno=%d tty_fd=%d tty_tcdrain=%d errno=%d\n",
           is_tty, r_stdout, e_stdout, ttyfd, r_tty, e_tty);
    fflush(stdout);
    /* Drain diagnostics and final result line again. */
    tcdrain(STDOUT_FILENO);
    if (ttyfd >= 0) {
        tcdrain(ttyfd);
        fsync(ttyfd);
        close(ttyfd);
    }
    /* Let PL011/TTY bottom halves and QEMU chardev flush the tail. */
    usleep(150000);
    sync();
    reboot(RB_POWER_OFF);
}


/* read_file_all_status: returns NULL on open/read/alloc error; successful
 * zero-byte read returns a non-NULL empty string. err_out (optional) is set
 * to 0 on success or an errno-style value on failure. */
static char *read_file_all_status(const char *path, size_t max_size,
                                  size_t *out_len, int *err_out) {
    int fd;
    char *buf;
    size_t cap = 4096, len = 0;

    if (err_out)
        *err_out = 0;
    fd = open(path, O_RDONLY);
    if (fd < 0) {
        if (err_out)
            *err_out = errno;
        return NULL;
    }
    buf = malloc(cap);
    if (!buf) {
        if (err_out)
            *err_out = ENOMEM;
        close(fd);
        return NULL;
    }
    for (;;) {
        ssize_t n;
        if (len + 1 >= cap) {
            char *nb;
            if (cap >= max_size) {
                /* Tolerate truncation but never overflow. */
                break;
            }
            cap = cap * 2 > max_size ? max_size : cap * 2;
            nb = realloc(buf, cap);
            if (!nb) {
                if (err_out)
                    *err_out = ENOMEM;
                free(buf);
                close(fd);
                return NULL;
            }
            buf = nb;
        }
        n = read(fd, buf + len, cap - len - 1);
        if (n < 0) {
            if (err_out)
                *err_out = errno ? errno : EIO;
            free(buf);
            close(fd);
            return NULL;
        }
        if (n == 0)
            break;
        len += (size_t)n;
    }
    close(fd);
    buf[len] = 0;
    if (out_len)
        *out_len = len;
    return buf;
}

static char *read_file_all(const char *path, size_t max_size, size_t *out_len) {
    return read_file_all_status(path, max_size, out_len, NULL);
}

static char *read_file_trim(const char *path, char *fallback) {
    char *buf = read_file_all(path, 65536, NULL);
    char *p;

    if (!buf)
        return fallback;
    p = buf;
    while (*p && isspace((unsigned char)*p))
        p++;
    {
        char *e = p + strlen(p);
        while (e > p && isspace((unsigned char)e[-1]))
            e--;
        *e = 0;
    }
    if (p != buf)
        memmove(buf, p, strlen(p) + 1);
    return buf;
}

static int count_cpu_list(const char *s) {
    int count = 0;

    if (!s)
        return 0;
    while (*s) {
        char *end;
        long a, b;
        while (*s && !isdigit((unsigned char)*s))
            s++;
        if (!*s)
            break;
        a = strtol(s, &end, 10);
        s = end;
        if (*s == '-') {
            s++;
            b = strtol(s, &end, 10);
            s = end;
        } else {
            b = a;
        }
        if (b >= a)
            count += (int)(b - a + 1);
        if (*s == ',')
            s++;
    }
    return count;
}

static void snapshot_cpu_uname(const char *phase) {
    struct utsname u;
    char *online = read_file_trim("/sys/devices/system/cpu/online", NULL);
    int count = count_cpu_list(online);

    if (uname(&u) == 0)
        printf("[VCORE_LINUX_INIT] SNAP phase=%s uname_sysname=%s uname_release=%s\n",
               phase, u.sysname, u.release);
    else
        printf("[VCORE_LINUX_INIT] SNAP phase=%s uname_sysname=unknown uname_release=unknown\n",
               phase);
    printf("[VCORE_LINUX_INIT] SNAP phase=%s cpu_online=%s cpu_count=%d\n",
           phase, online ? online : "unknown", count);
    free(online);
}

static int kasan_symbols_present(void) {
    int fd = open("/proc/kallsyms", O_RDONLY);
    char *buf;
    int found = 0;

    if (fd < 0)
        return -1;
    buf = malloc(1 << 20);
    if (!buf) {
        close(fd);
        return -1;
    }
    while (!found) {
        ssize_t r = read(fd, buf, 1 << 20);
        if (r <= 0)
            break;
        /* Look for kasan_report / __asan_load / __asan_store symbols. */
        {
            ssize_t i;
            for (i = 0; i + 11 < r; i++) {
                if (!memcmp(buf + i, "kasan_report", 12) ||
                    !memcmp(buf + i, "__asan_load", 11)) {
                    found = 1;
                    break;
                }
            }
        }
    }
    free(buf);
    close(fd);
    return found;
}

static void snapshot_lockdep(const char *phase) {
    size_t len = 0;
    char *buf = read_file_all("/proc/lockdep_stats", 4 << 20, &len);
    int debug_locks = -1;
    int present = 0;

    if (buf) {
        present = 1;
        {
            char *p = buf;
            while ((p = strstr(p, "debug_locks")) != NULL) {
                char *q = strchr(p, ':');
                if (q) {
                    debug_locks = (int)strtol(q + 1, NULL, 10);
                    break;
                }
                p += 11;
            }
        }
        free(buf);
    }
    printf("[VCORE_LINUX_INIT] SNAP phase=%s lockdep_present=%d debug_locks=%d lockdep_bytes=%zu\n",
           phase, present, debug_locks, len);
}

/*
 * Return 0 for successful non-empty read, 1 for successful empty read
 * ("empty"), and -1 for open/read failure ("missing"). This keeps a missing
 * or unreadable debugfs file distinguishable from a legitimately empty value.
 */
static int read_snap_value(const char *path, char *out, size_t outsz) {
    size_t len = 0;
    int err = 0;
    char *buf = read_file_all_status(path, 65536, &len, &err);
    char *p, *e;
    size_t i, j = 0;
    int rc;

    if (!buf) {
        snprintf(out, outsz, "missing");
        return -1;
    }
    p = buf;
    while (*p && isspace((unsigned char)*p))
        p++;
    e = p + strlen(p);
    while (e > p && isspace((unsigned char)e[-1]))
        e--;
    *e = 0;
    if (p[0] == 0) {
        snprintf(out, outsz, "empty");
        rc = 1;
    } else {
        for (i = 0; p[i] && j + 1 < outsz; i++) {
            if (isspace((unsigned char)p[i]))
                continue;
            out[j++] = p[i];
        }
        out[j] = 0;
        rc = 0;
    }
    free(buf);
    return rc;
}

static void snapshot_dma_debug(const char *phase) {
    char disabled[128], error[128], total[128];
    char freee[128], mine[128], filter[128];
    int present = 1;

    if (read_snap_value("/sys/kernel/debug/dma-api/disabled", disabled, sizeof(disabled)) < 0)
        present = 0;
    if (read_snap_value("/sys/kernel/debug/dma-api/error_count", error, sizeof(error)) < 0)
        present = 0;
    if (read_snap_value("/sys/kernel/debug/dma-api/nr_total_entries", total, sizeof(total)) < 0)
        present = 0;
    if (read_snap_value("/sys/kernel/debug/dma-api/num_free_entries", freee, sizeof(freee)) < 0)
        present = 0;
    if (read_snap_value("/sys/kernel/debug/dma-api/min_free_entries", mine, sizeof(mine)) < 0)
        present = 0;
    if (read_snap_value("/sys/kernel/debug/dma-api/driver_filter", filter, sizeof(filter)) < 0)
        present = 0;
    printf("[VCORE_LINUX_INIT] SNAP phase=%s dma_debug_present=%d dma_api_disabled=%s dma_error_count=%s "
           "dma_nr_total_entries=%s dma_num_free_entries=%s dma_min_free_entries=%s dma_driver_filter=%s\n",
           phase, present, disabled, error, total, freee, mine, filter);
}

static void snapshot_irq(const char *phase) {
    size_t len = 0;
    char *buf = read_file_all("/proc/interrupts", 262144, &len);
    int found = 0, irqnum = -1;
    unsigned long total = 0;
    unsigned long counts[64] = {0};
    char percpu[512];
    int ncpu = 0;

    percpu[0] = 0;
    if (buf) {
        char *online = read_file_trim("/sys/devices/system/cpu/online", NULL);
        ncpu = count_cpu_list(online);
        free(online);
        if (ncpu > 64)
            ncpu = 64;
        {
            char *line = buf;
            while (line && *line) {
                char *nl = strchr(line, '\n');
                if (nl)
                    *nl = 0;
                if (strstr(line, "vcore-dma")) {
                    char *p = line;
                    while (*p && isspace((unsigned char)*p))
                        p++;
                    irqnum = (int)strtol(p, &p, 10);
                    while (*p == ':')
                        p++;
                    for (int i = 0; i < ncpu; i++) {
                        while (*p && isspace((unsigned char)*p))
                            p++;
                        if (!*p)
                            break;
                        counts[i] = strtoul(p, &p, 10);
                        total += counts[i];
                    }
                    found = 1;
                    break;
                }
                if (!nl)
                    break;
                line = nl + 1;
            }
        }
        free(buf);
    }
    for (int i = 0; i < ncpu; i++) {
        char tmp[32];
        size_t used = strlen(percpu);
        snprintf(tmp, sizeof(tmp), "%s%lu", i ? "," : "", counts[i]);
        if (used + strlen(tmp) + 1 < sizeof(percpu))
            strcat(percpu, tmp);
    }
    printf("[VCORE_LINUX_INIT] SNAP phase=%s irq_vcore_found=%d irq_vcore_num=%d irq_vcore_total=%lu irq_vcore_percpu=%s\n",
           phase, found, irqnum, total, percpu[0] ? percpu : "none");
}

static void print_snapshot(const char *phase) {
    snapshot_cpu_uname(phase);
    printf("[VCORE_LINUX_INIT] SNAP phase=%s kasan_symbols_present=%d\n",
           phase, kasan_symbols_present());
    snapshot_lockdep(phase);
    snapshot_dma_debug(phase);
    snapshot_irq(phase);
}

int main(void) {
    struct utsname u;
    char pbuf[256];
    char retry_pbuf[256];
    const char *params = "";
    const char *retry_params = "";
    int ret;
    int expect_probe_fail = access("/expect_probe_fail", R_OK) == 0;
    int selftest_reprobe = access("/selftest_fail_reprobe", R_OK) == 0;

    setvbuf(stdout, NULL, _IONBF, 0);
    printf("[VCORE_LINUX_INIT] start\n");
    mkdir("/proc", 0755);
    mkdir("/sys", 0755);
    mkdir("/dev", 0755);
    mkdir("/tmp", 0777);
    mount_ok("proc", "/proc", "proc");
    mount_ok("sysfs", "/sys", "sysfs");
    mount_ok("devtmpfs", "/dev", "devtmpfs");
    mkdir("/sys/kernel/debug", 0755);
    mount_ok("debugfs", "/sys/kernel/debug", "debugfs");
    if (uname(&u) == 0)
        printf("[VCORE_LINUX_INIT] kernel=%s release=%s\n", u.sysname, u.release);
    print_snapshot("before");

    if (access("/pre.ko", R_OK) == 0) {
        char pre_params[256];
        const char *pp = "";
        if (read_trim("/pre.params", pre_params, sizeof(pre_params)) > 0)
            pp = pre_params;
        if (load_module("/pre.ko", pp) != 0)
            set_fail("load pre module failed");
    }
    if (failed)
        goto done;

    if (read_trim("/vcore_dma.params", pbuf, sizeof(pbuf)) > 0)
        params = pbuf;
    ret = load_module("/vcore_dma.ko", params);
    if (ret != 0)
        set_fail("load vcore_dma failed ret=%d", ret);

    if (!failed && expect_probe_fail) {
        if (driver_bound())
            set_fail("probe unexpectedly bound for invalid-window test");
        else
            printf("[VCORE_LINUX_INIT] expected probe failure OK (device unbound)\n");
        goto done;
    }

    if (!failed && selftest_reprobe) {
        if (driver_bound())
            set_fail("first probe unexpectedly bound in selftest-fail test");
        else
            printf("[VCORE_LINUX_INIT] expected selftest failure OK (device unbound)\n");
        if (failed)
            goto done;
        errno = 0;
        ret = (int)syscall(SYS_delete_module, "vcore_dma", 0);
        printf("[VCORE_LINUX_INIT] delete_module vcore_dma ret=%d errno=%d (%s)\n",
               ret, errno, strerror(errno));
        if (ret != 0) {
            set_fail("delete_module vcore_dma failed");
            goto done;
        }
        if (read_trim("/vcore_dma_retry.params", retry_pbuf, sizeof(retry_pbuf)) > 0)
            retry_params = retry_pbuf;
        ret = load_module("/vcore_dma.ko", retry_params);
        if (ret != 0) {
            set_fail("retry load vcore_dma failed ret=%d", ret);
            goto done;
        }
        if (!driver_bound()) {
            set_fail("retry probe did not bind");
            goto done;
        }
        printf("[VCORE_LINUX_INIT] retry probe bound OK\n");
        run_dmatest_if_present();
        run_test_module_if_present();
        goto done;
    }

    if (!failed && !driver_bound())
        set_fail("vcore_dma probe did not bind (see UART)");

    if (!failed)
        run_dmatest_if_present();
    if (!failed)
        run_test_module_if_present();

done:
    print_snapshot("after");
    if (!failed)
        print_latency_stats();
    fflush(stdout);
    if (failed)
        printf("[VCORE_LINUX_INIT] RESULT: FAIL (%s)\n", fail_reason);
    else
        printf("[VCORE_LINUX_INIT] PASS\n");
    drain_and_poweroff();
    for (;;) pause();
    return 0;
}
