/* CORE-01 negative fixture: guest powers off without VCORE_FINISH.
 * QEMU exits normally (rc=0) while the SV testbench waits forever; the shared
 * supervisor must detect SV hang-after-QEMU-exit, kill only this instance and
 * return nonzero within a bounded time with logs/meta preserved. */
#define _GNU_SOURCE
#include <stdio.h>
#include <unistd.h>
#include <sys/reboot.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <termios.h>
#include <fcntl.h>

int main(void)
{
    int ttyfd;
    setvbuf(stdout, NULL, _IONBF, 0);
    mkdir("/proc", 0755); mkdir("/sys", 0755); mkdir("/dev", 0755);
    mount("proc", "/proc", "proc", 0, NULL);
    mount("sysfs", "/sys", "sysfs", 0, NULL);
    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    printf("[AXI11_EARLY] boot\n");
    printf("[AXI11_EARLY] poweroff_without_finish\n");
    fflush(stdout);
    tcdrain(STDOUT_FILENO);
    ttyfd = open("/dev/ttyAMA0", O_WRONLY | O_NOCTTY);
    if (ttyfd >= 0) { tcdrain(ttyfd); fsync(ttyfd); close(ttyfd); }
    usleep(100000);
    sync();
    reboot(RB_POWER_OFF);
    for (;;) pause();
    return 0;
}
