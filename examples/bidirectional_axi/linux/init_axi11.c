/* AXI-11 Linux initramfs init: load bidir_axi_dma driver, run userspace test. */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <errno.h>
#include <termios.h>
#include <sys/utsname.h>
#include <ctype.h>

static int failed;
static char fail_reason[256];

static void set_fail(const char *fmt, ...)
{
    va_list ap;
    if (failed)
        return;
    failed = 1;
    va_start(ap, fmt);
    vsnprintf(fail_reason, sizeof(fail_reason), fmt, ap);
    va_end(ap);
    printf("[AXI11_LINUX_INIT] FAIL: %s\n", fail_reason);
}

static void mount_ok(const char *src, const char *tgt, const char *fstype)
{
    if (mount(src, tgt, fstype, 0, NULL) != 0)
        printf("[AXI11_LINUX_INIT] mount %s failed: %s\n", tgt, strerror(errno));
}

static int load_module(const char *path, const char *params)
{
    int fd = open(path, O_RDONLY);
    int ret;
    if (fd < 0) {
        printf("[AXI11_LINUX_INIT] open %s failed: %s\n", path, strerror(errno));
        return -1;
    }
    errno = 0;
    ret = (int)syscall(SYS_finit_module, fd, params ? params : "", 0);
    close(fd);
    printf("[AXI11_LINUX_INIT] finit_module %s params=\"%s\" ret=%d errno=%d (%s)\n",
           path, params ? params : "", ret, errno, strerror(errno));
    return ret;
}

static int driver_bound(void)
{
    return access("/sys/bus/platform/drivers/bidir-axi-dma/e000000.bidir_axi_dma", F_OK) == 0;
}

static void dump_irq_line(const char *tag)
{
    FILE *f = fopen("/proc/interrupts", "r");
    char line[512];
    int found = 0;
    if (!f) {
        printf("[AXI11_LINUX_INIT] %s /proc/interrupts open failed: %s\n", tag, strerror(errno));
        return;
    }
    while (fgets(line, sizeof(line), f)) {
        if (strstr(line, "bidir-axi-dma") || strstr(line, "bidir_axi_dma")) {
            line[strcspn(line, "\r\n")] = 0;
            printf("[AXI11_LINUX_INIT] %s irq_line=%s\n", tag, line);
            found++;
        }
    }
    fclose(f);
    if (!found)
        printf("[AXI11_LINUX_INIT] %s irq_line_missing\n", tag);
}

static void drain_and_poweroff(void)
{
    int ttyfd;
    fflush(stdout);
    fflush(stderr);
    tcdrain(STDOUT_FILENO);
    ttyfd = open("/dev/ttyAMA0", O_WRONLY | O_NOCTTY);
    if (ttyfd >= 0) {
        tcdrain(ttyfd);
        fsync(ttyfd);
        close(ttyfd);
    }
    printf("[AXI11_LINUX_INIT] uart_drain\n");
    fflush(stdout);
    tcdrain(STDOUT_FILENO);
    usleep(150000);
    sync();
    reboot(RB_POWER_OFF);
}

int main(void)
{
    struct utsname u;
    pid_t pid;
    int status = -1;

    setvbuf(stdout, NULL, _IONBF, 0);
    printf("[AXI11_LINUX_INIT] start\n");
    mkdir("/proc", 0755); mkdir("/sys", 0755); mkdir("/dev", 0755); mkdir("/tmp", 0777);
    mount_ok("proc", "/proc", "proc");
    mount_ok("sysfs", "/sys", "sysfs");
    mount_ok("devtmpfs", "/dev", "devtmpfs");
    if (uname(&u) == 0)
        printf("[AXI11_LINUX_INIT] kernel=%s release=%s\n", u.sysname, u.release);

    if (load_module("/bidir_axi_dma.ko", "") != 0)
        set_fail("load bidir_axi_dma.ko failed");
    if (!failed && !driver_bound())
        set_fail("bidir_axi_dma driver did not bind");
    if (!failed) {
        int i;
        for (i = 0; i < 100 && access("/dev/bidir_axi_dma", R_OK | W_OK) != 0; i++)
            usleep(10000);
        if (access("/dev/bidir_axi_dma", R_OK | W_OK) != 0)
            set_fail("/dev/bidir_axi_dma not available");
        else
            printf("[AXI11_LINUX_INIT] driver_bound=1 dev_ready=1\n");
        dump_irq_line("before");
    }

    if (!failed) {
        pid = fork();
        if (pid < 0) {
            set_fail("fork failed: %d", errno);
        } else if (pid == 0) {
            char *argv[] = { "/axi11_test", NULL };
            char *envp[] = { "PATH=/sbin:/bin:/usr/sbin:/usr/bin", NULL };
            execve("/axi11_test", argv, envp);
            _exit(127);
        } else {
            if (waitpid(pid, &status, 0) != pid) {
                set_fail("waitpid failed: %d", errno);
            } else if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
                set_fail("axi11_test failed status=0x%x", status);
            } else {
                printf("[AXI11_LINUX_INIT] test exit=%d PASS\n", WEXITSTATUS(status));
            }
        }
    }
    if (!failed) {
        dump_irq_line("after");
        printf("[AXI11_LINUX_INIT] PASS\n");
    } else {
        printf("[AXI11_LINUX_INIT] RESULT: FAIL (%s)\n", fail_reason);
    }
    drain_and_poweroff();
    for (;;) pause();
    return 0;
}
