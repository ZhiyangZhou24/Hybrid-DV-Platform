/* AXI-11 Linux userspace test for /dev/bidir_axi_dma (R3/R4 coverage).
 * Covers MMIO + raw-start guard, DMA 32B/256B consistency, error recovery,
 * timeout/quiesce, signal interruption, persistent BUSY + late IRQ recovery,
 * fd-held unbind, in-flight unbind, rebind and final debug finish.
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "bidir_axi_dma_uapi.h"

#define UNBIND_PATH "/sys/bus/platform/drivers/bidir-axi-dma/unbind"
#define BIND_PATH   "/sys/bus/platform/drivers/bidir-axi-dma/bind"
#define PLAT_DEV    "e000000.bidir_axi_dma"

static volatile sig_atomic_t got_alarm;

static void alarm_handler(int sig)
{
    (void)sig;
    got_alarm = 1;
}

static int fail_step(const char *what, int fd)
{
    printf("AXI11_LINUX_FAIL step=%s errno=%d (%s)\n", what, errno, strerror(errno));
    if (fd >= 0)
        close(fd);
    return 1;
}

static int64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int mmio_rw(int fd, uint32_t off, int write, uint32_t wval, uint32_t *rval)
{
    struct bidir_axi_mmio_req r;
    memset(&r, 0, sizeof(r));
    r.offset = off; r.write = write; r.wval = wval;
    errno = 0;
    if (ioctl(fd, BIDIR_AXI_IOC_MMIO, &r) != 0)
        return -1;
    if (rval)
        *rval = r.rval;
    return 0;
}

static int sysfs_write_dev(const char *path, const char *dev)
{
    int fd = open(path, O_WRONLY);
    ssize_t n;
    if (fd < 0)
        return -1;
    n = write(fd, dev, strlen(dev));
    close(fd);
    return (n == (ssize_t)strlen(dev)) ? 0 : -1;
}

static int wait_dev_node(int ms)
{
    int i;
    for (i = 0; i < ms / 10; i++) {
        if (access("/dev/bidir_axi_dma", R_OK | W_OK) == 0)
            return 0;
        usleep(10000);
    }
    return -1;
}

static int run_dma_req(int fd, unsigned int cmd, struct bidir_axi_dma_req *r,
                       int exp_ret, int exp_errno, const char *what)
{
    int ret;
    errno = 0;
    ret = ioctl(fd, cmd, r);
    if (exp_ret == 0) {
        if (ret != 0) {
            printf("AXI11_LINUX_FAIL %s ioctl_ret=%d errno=%d status=0x%x\n",
                   what, ret, errno, r->status);
            return 1;
        }
    } else if (ret != -1 || errno != exp_errno) {
        printf("AXI11_LINUX_FAIL %s ioctl_ret=%d errno=%d exp_errno=%d status=0x%x\n",
               what, ret, errno, exp_errno, r->status);
        return 1;
    }
    return 0;
}

static int run_dma(int fd, uint32_t len, uint32_t seed, uint32_t timeout_ms,
                   uint32_t *irq_delta)
{
    struct bidir_axi_dma_req r;
    memset(&r, 0, sizeof(r));
    r.len = len; r.seed = seed; r.timeout_ms = timeout_ms;
    if (run_dma_req(fd, BIDIR_AXI_IOC_DMA_RUN, &r, 0, 0, "dma_run"))
        return 1;
    if ((r.status & 0x7u) != 0x2u || r.last_len != len || !r.data_ok ||
        !r.sram_ok || r.busy_after != 0u || r.irq_delta == 0u) {
        printf("AXI11_LINUX_FAIL dma_check len=%u status=0x%x last_len=%u data_ok=%u sram_ok=%u busy=%u irq_delta=%u recovered=%u\n",
               len, r.status, r.last_len, r.data_ok, r.sram_ok, r.busy_after,
               r.irq_delta, r.recovered);
        return 1;
    }
    if (irq_delta)
        *irq_delta += r.irq_delta;
    printf("AXI11_LINUX_DMA_PASS len=%u status=0x%x last_len=%u irq_delta=%u data_ok=%u sram_ok=%u recovered=%u\n",
           len, r.status, r.last_len, r.irq_delta, r.data_ok, r.sram_ok, r.recovered);
    return 0;
}

static int test_signal_interrupt(int fd, uint32_t *irq_total)
{
    struct sigaction sa;
    struct itimerval it;
    struct bidir_axi_dma_req r;
    int ret;

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = alarm_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; /* no SA_RESTART: ioctl must return EINTR */
    if (sigaction(SIGALRM, &sa, NULL) != 0)
        return fail_step("sigaction", fd);
    got_alarm = 0;
    memset(&it, 0, sizeof(it));
    it.it_value.tv_usec = 30000; /* 30 ms, inside delay_cycles window */
    if (setitimer(ITIMER_REAL, &it, NULL) != 0)
        return fail_step("setitimer", fd);

    memset(&r, 0, sizeof(r));
    r.len = 32u; r.seed = 0x7777u; r.timeout_ms = 5000u;
    r.delay_cycles = 500000u; r.quiesce_ms = 5000u;
    errno = 0;
    ret = ioctl(fd, BIDIR_AXI_IOC_DMA_RUN, &r);
    memset(&it, 0, sizeof(it));
    setitimer(ITIMER_REAL, &it, NULL);
    if (ret != -1 || errno != EINTR || !got_alarm) {
        printf("AXI11_LINUX_FAIL signal_interrupt ret=%d errno=%d alarm=%d\n",
               ret, errno, (int)got_alarm);
        return 1;
    }
    if (r.busy_after != 0u || r.irq_delta == 0u) {
        printf("AXI11_LINUX_FAIL signal_quiesce busy_after=%u irq_delta=%u status=0x%x\n",
               r.busy_after, r.irq_delta, r.status);
        return 1;
    }
    *irq_total += r.irq_delta;
    printf("AXI11_LINUX_SIGNAL_PASS errno=EINTR busy_after=0 irq_delta=%u status=0x%x\n",
           r.irq_delta, r.status);
    if (run_dma(fd, 32u, 0x8888u, 2000u, irq_total))
        return 1;
    printf("AXI11_LINUX_SIGNAL_RECOVER_PASS irq_total=%u\n", *irq_total);
    return 0;
}

static int test_busy_late_irq(int fd, uint32_t *irq_total)
{
    struct bidir_axi_dma_req r;
    uint32_t v = 0;

    /* 1. Timeout while DUT remains busy longer than quiesce window. */
    memset(&r, 0, sizeof(r));
    r.len = 32u; r.seed = 0x5555u; r.timeout_ms = 5u;
    r.delay_cycles = 500000u; r.quiesce_ms = 20u;
    if (run_dma_req(fd, BIDIR_AXI_IOC_DMA_TIMEOUT, &r, -1, ETIMEDOUT, "busy_timeout"))
        return 1;
    if (r.busy_after != 1u) {
        printf("AXI11_LINUX_FAIL busy_timeout_expected_busy busy_after=%u status=0x%x\n",
               r.busy_after, r.status);
        return 1;
    }
    printf("AXI11_LINUX_BUSY_TIMEOUT_PASS status=0x%x busy_after=1\n", r.status);

    /* 2. Immediate reuse while old DMA still active must return -EBUSY and
     *    must not overwrite descriptors/buffer or start new hardware. */
    memset(&r, 0, sizeof(r));
    r.len = 32u; r.seed = 0x9999u; r.timeout_ms = 2000u;
    if (run_dma_req(fd, BIDIR_AXI_IOC_DMA_RUN, &r, -1, EBUSY, "busy_reject"))
        return 1;
    printf("AXI11_LINUX_BUSY_REJECT_PASS errno=EBUSY busy_after=%u\n", r.busy_after);

    errno = 0;
    if (mmio_rw(fd, 0x1c, 1, 0xdeadbeefu, &v) != -1 || errno != EBUSY) {
        printf("AXI11_LINUX_FAIL mmio_fault_reject errno=%d\n", errno);
        return 1;
    }
    printf("AXI11_LINUX_MMIO_FAULT_REJECT_PASS errno=EBUSY\n");

    errno = 0;
    if (mmio_rw(fd, 0x00, 1, 1u, &v) != -1 || errno != EPERM) {
        printf("AXI11_LINUX_FAIL mmio_start_reject errno=%d\n", errno);
        return 1;
    }
    printf("AXI11_LINUX_MMIO_START_REJECT_PASS errno=EPERM\n");

    /* 3. Let old delayed DMA finish and its late IRQ be delivered/handled.
     *    Next DMA must recover only after idle+late-IRQ sync, then succeed
     *    with irq_delta=1 attributed solely to the new request. */
    usleep(400000u);
    memset(&r, 0, sizeof(r));
    r.len = 32u; r.seed = 0xaaaau; r.timeout_ms = 2000u;
    if (run_dma_req(fd, BIDIR_AXI_IOC_DMA_RUN, &r, 0, 0, "late_recover"))
        return 1;
    if (r.recovered != 1u || r.irq_delta != 1u || r.busy_after != 0u ||
        !r.data_ok || !r.sram_ok || r.last_len != 32u || (r.status & 0x7u) != 0x2u) {
        printf("AXI11_LINUX_FAIL late_recover fields recovered=%u irq_delta=%u busy=%u status=0x%x last_len=%u data=%u sram=%u\n",
               r.recovered, r.irq_delta, r.busy_after, r.status, r.last_len,
               r.data_ok, r.sram_ok);
        return 1;
    }
    *irq_total += r.irq_delta;
    printf("AXI11_LINUX_BUSY_RECOVER_PASS recovered=1 irq_delta=1 status=0x%x last_len=%u\n",
           r.status, r.last_len);
    printf("AXI11_LINUX_LATE_IRQ_RECOVER_PASS recovered=1 irq_delta=1 irq_total=%u\n",
           *irq_total);
    return 0;
}

static int test_unbind_fd(uint32_t *irq_total)
{
    int oldfd, newfd;
    uint32_t v = 0;

    oldfd = open("/dev/bidir_axi_dma", O_RDWR);
    if (oldfd < 0)
        return fail_step("unbind_fd_open_old", -1);
    if (mmio_rw(oldfd, 0x1c, 1, 0x13579bdfu, &v) || v != 0x13579bdfu)
        return fail_step("unbind_fd_mmio_before", oldfd);
    if (sysfs_write_dev(UNBIND_PATH, PLAT_DEV) != 0)
        return fail_step("unbind_fd_unbind", oldfd);
    errno = 0;
    if (mmio_rw(oldfd, 0x1c, 0, 0, &v) != -1 || errno != ENODEV) {
        printf("AXI11_LINUX_FAIL unbind_fd_oldfd_after_unbind errno=%d\n", errno);
        return 1;
    }
    if (sysfs_write_dev(BIND_PATH, PLAT_DEV) != 0)
        return fail_step("unbind_fd_bind", oldfd);
    if (wait_dev_node(2000) != 0)
        return fail_step("unbind_fd_wait_dev", oldfd);
    /* Old fd stays ENODEV even after rebind. */
    errno = 0;
    if (mmio_rw(oldfd, 0x1c, 0, 0, &v) != -1 || errno != ENODEV) {
        printf("AXI11_LINUX_FAIL unbind_fd_oldfd_after_rebind errno=%d\n", errno);
        return 1;
    }
    newfd = open("/dev/bidir_axi_dma", O_RDWR);
    if (newfd < 0)
        return fail_step("unbind_fd_open_new", oldfd);
    if (mmio_rw(newfd, 0x1c, 1, 0x2468ace0u, &v) || v != 0x2468ace0u)
        return fail_step("unbind_fd_mmio_new", newfd);
    if (run_dma(newfd, 32u, 0xbbbbu, 2000u, irq_total))
        return 1;
    close(newfd);
    close(oldfd);
    printf("AXI11_LINUX_UNBIND_FD_PASS oldfd_errno=ENODEV after_rebind_oldfd=ENODEV\n");
    printf("AXI11_LINUX_REBIND_PASS new_dma_ok irq_total=%u\n", *irq_total);
    return 0;
}

static int test_unbind_inflight(uint32_t *irq_total)
{
    int oldfd, pp[2], status = 0;
    pid_t pid;
    char c;
    int64_t t0, elapsed;
    uint32_t v = 0;
    int newfd;

    oldfd = open("/dev/bidir_axi_dma", O_RDWR);
    if (oldfd < 0)
        return fail_step("inflight_open_old", -1);
    if (pipe(pp) != 0)
        return fail_step("inflight_pipe", oldfd);
    pid = fork();
    if (pid < 0)
        return fail_step("inflight_fork", oldfd);
    if (pid == 0) {
        struct bidir_axi_dma_req r;
        int ret;
        close(pp[0]);
        memset(&r, 0, sizeof(r));
        r.len = 32u; r.seed = 0xccccu; r.timeout_ms = 5000u;
        r.delay_cycles = 1000000u; r.quiesce_ms = 5000u;
        write(pp[1], "S", 1);
        errno = 0;
        ret = ioctl(oldfd, BIDIR_AXI_IOC_DMA_RUN, &r);
        if (ret == -1 && errno == ENODEV && r.busy_after == 0u)
            _exit(0);
        printf("AXI11_LINUX_INFLIGHT_CHILD_FAIL ret=%d errno=%d busy=%u status=0x%x\n",
               ret, errno, r.busy_after, r.status);
        _exit(30 + (errno & 0x3f));
    }
    close(pp[1]);
    if (read(pp[0], &c, 1) != 1)
        return fail_step("inflight_child_start", oldfd);
    close(pp[0]);
    usleep(50000u); /* ensure child ioctl entered DMA wait and DUT active */
    t0 = now_ms();
    if (sysfs_write_dev(UNBIND_PATH, PLAT_DEV) != 0)
        return fail_step("inflight_unbind", oldfd);
    elapsed = now_ms() - t0;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        printf("AXI11_LINUX_FAIL inflight_child_status=0x%x\n", status);
        return 1;
    }
    if (elapsed < 20) {
        printf("AXI11_LINUX_FAIL inflight_unbind_too_fast elapsed_ms=%lld (DMA was not active?)\n",
               (long long)elapsed);
        return 1;
    }
    errno = 0;
    if (mmio_rw(oldfd, 0x1c, 0, 0, &v) != -1 || errno != ENODEV) {
        printf("AXI11_LINUX_FAIL inflight_oldfd_after_unbind errno=%d\n", errno);
        return 1;
    }
    if (sysfs_write_dev(BIND_PATH, PLAT_DEV) != 0)
        return fail_step("inflight_bind", oldfd);
    if (wait_dev_node(2000) != 0)
        return fail_step("inflight_wait_dev", oldfd);
    newfd = open("/dev/bidir_axi_dma", O_RDWR);
    if (newfd < 0)
        return fail_step("inflight_open_new", oldfd);
    if (run_dma(newfd, 32u, 0xddddu, 2000u, irq_total))
        return 1;
    close(newfd);
    close(oldfd);
    printf("AXI11_LINUX_UNBIND_INFLIGHT_PASS elapsed_ms=%lld child_ret=ENODEV busy_after=0\n",
           (long long)elapsed);
    printf("AXI11_LINUX_UNBIND_INFLIGHT_REBIND_PASS new_dma_ok irq_total=%u\n", *irq_total);
    return 0;
}

int main(void)
{
    int fd;
    uint32_t v = 0, irq_total = 0;

    setvbuf(stdout, NULL, _IONBF, 0);
    fd = open("/dev/bidir_axi_dma", O_RDWR);
    if (fd < 0)
        return fail_step("open", -1);
    printf("AXI11_LINUX_TEST open_ok\n");

    /* 1. MMIO CSR read/write + raw START/delay/clear guard. */
    if (mmio_rw(fd, 0x1c, 1, 0xa5a55a5au, &v) || v != 0xa5a55a5au)
        return fail_step("mmio_scratch1", fd);
    if (mmio_rw(fd, 0x1c, 1, 0x12345678u, &v) || v != 0x12345678u)
        return fail_step("mmio_scratch2", fd);
    if (mmio_rw(fd, 0x10, 1, 0x55667788u, &v) || v != 0x55667788u)
        return fail_step("mmio_desc_lo", fd);
    if (mmio_rw(fd, 0x14, 1, 0x11223344u, &v) || v != 0x11223344u)
        return fail_step("mmio_desc_hi", fd);
    if (mmio_rw(fd, 0x04, 0, 0, &v) || (v & 0x1u) != 0u)
        return fail_step("mmio_status_idle", fd);
    errno = 0;
    if (mmio_rw(fd, 0x00, 1, 1u, &v) != -1 || errno != EPERM) {
        printf("AXI11_LINUX_FAIL mmio_raw_ctrl errno=%d\n", errno);
        return 1;
    }
    errno = 0;
    if (mmio_rw(fd, 0x2c, 1, 100u, &v) != -1 || errno != EPERM) {
        printf("AXI11_LINUX_FAIL mmio_raw_delay errno=%d\n", errno);
        return 1;
    }
    errno = 0;
    if (mmio_rw(fd, 0x40, 1, 0u, &v) != -1 || errno != EPERM) {
        printf("AXI11_LINUX_FAIL mmio_raw_irq_clear errno=%d\n", errno);
        return 1;
    }
    if (mmio_rw(fd, 0x04, 0, 0, &v) || (v & 0x1u) != 0u)
        return fail_step("mmio_status_after_guard", fd);
    printf("AXI11_LINUX_MMIO_GUARD_PASS raw_ctrl/delay/irq_clear_EPERM\n");
    printf("AXI11_LINUX_MMIO_PASS scratch=0x12345678 desc_lo=0x55667788 desc_hi=0x11223344\n");

    /* 2. Descriptor DMA consistency: 32B + 256B. */
    if (run_dma(fd, 32u, 0x1111u, 2000u, &irq_total))
        return fail_step("dma_32", fd);
    if (run_dma(fd, 256u, 0x2222u, 2000u, &irq_total))
        return fail_step("dma_256", fd);
    printf("AXI11_LINUX_DMA_ALL_PASS irq_total=%u\n", irq_total);

    /* 3. Error path (invalid descriptor len=0) + recovery. */
    {
        struct bidir_axi_dma_req r;
        memset(&r, 0, sizeof(r));
        r.len = 32u; r.seed = 0x3333u; r.timeout_ms = 2000u;
        if (run_dma_req(fd, BIDIR_AXI_IOC_DMA_ERROR, &r, -1, EIO, "dma_error"))
            return fail_step("dma_error_status", fd);
        if ((r.status & 0x4u) == 0u)
            return fail_step("dma_error_status_bit", fd);
        irq_total += r.irq_delta;
        printf("AXI11_LINUX_ERROR_PASS status=0x%x irq_delta=%u\n", r.status, r.irq_delta);
    }
    if (run_dma(fd, 32u, 0x4444u, 2000u, &irq_total))
        return fail_step("dma_error_recover", fd);
    printf("AXI11_LINUX_ERROR_RECOVER_PASS irq_total=%u\n", irq_total);

    /* 4. Timeout path (default 2M IRQ_DELAY, quiesce succeeds) + recovery. */
    {
        struct bidir_axi_dma_req r;
        memset(&r, 0, sizeof(r));
        r.len = 32u; r.seed = 0x5555u; r.timeout_ms = 10u;
        if (run_dma_req(fd, BIDIR_AXI_IOC_DMA_TIMEOUT, &r, -1, ETIMEDOUT, "dma_timeout"))
            return fail_step("dma_timeout_status", fd);
        if (r.busy_after != 0u)
            return fail_step("dma_timeout_quiesce_busy", fd);
        irq_total += r.irq_delta;
        printf("AXI11_LINUX_TIMEOUT_PASS status=0x%x last_len=%u irq_delta=%u busy_after=0\n",
               r.status, r.last_len, r.irq_delta);
    }
    if (run_dma(fd, 32u, 0x6666u, 2000u, &irq_total))
        return fail_step("dma_timeout_recover", fd);
    printf("AXI11_LINUX_TIMEOUT_RECOVER_PASS irq_total=%u\n", irq_total);

    /* 5. Signal interruption during delayed DMA + quiesce + recovery. */
    if (test_signal_interrupt(fd, &irq_total))
        return 1;

    /* 6. Persistent BUSY timeout + reject reuse + late IRQ sync + recovery. */
    if (test_busy_late_irq(fd, &irq_total))
        return 1;

    close(fd);

    /* 7. fd-held unbind, old fd ENODEV, rebind and new DMA. */
    if (test_unbind_fd(&irq_total))
        return 1;

    /* 8. In-flight DMA unbind, old fd ENODEV, rebind and new DMA. */
    if (test_unbind_inflight(&irq_total))
        return 1;

    /* 9. Final debug finish page write (triggers TB final handshake check). */
    fd = open("/dev/bidir_axi_dma", O_RDWR);
    if (fd < 0)
        return fail_step("finish_open", -1);
    if (ioctl(fd, BIDIR_AXI_IOC_FINISH) != 0)
        return fail_step("finish_ioctl", fd);
    printf("AXI11_LINUX_FINISH_PASS\n");
    close(fd);
    printf("AXI11_LINUX_ALL_PASS irq_total=%u\n", irq_total);
    return 0;
}
