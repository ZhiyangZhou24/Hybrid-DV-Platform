/* PLAT-03 C mock SV-side responder for QEMU axi-proxy IRQ sampler race test.
 * MMIO protocol: write 0x00 -> drive IRQ line high; write 0x04 -> low;
 * read 0x08 -> hammer/read value; write finish page -> report + exit. */
#include "dpi_bridge.h"
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t timed_out;
static void on_alarm(int sig) { (void)sig; timed_out = 1; }

int main(int argc, char **argv) {
    const char *shm = argc > 1 ? argv[1] : "/tmp/hdvsoc-irq-race-bridge";
    unsigned long high = 0, low = 0, reads = 0;
    int finish = 0;
    signal(SIGALRM, on_alarm);
    alarm(30);
    if (dpi_bridge_attach(shm, 0) != 0) {
        fprintf(stderr, "IRQ_RACE_RESPONDER: FAIL attach\n");
        return 1;
    }
    if (dpi_bridge_ready(0) != 0) {
        fprintf(stderr, "IRQ_RACE_RESPONDER: FAIL ready\n");
        return 1;
    }
    printf("IRQ_RACE_RESPONDER_READY\n");
    fflush(stdout);
    while (!timed_out && !finish) {
        int seq, addr, size, is_write;
        long long wdata;
        if (dpi_bridge_poll(0, &seq, &addr, &size, &is_write, &wdata) == 0) {
            usleep(20);
            continue;
        }
        long long rdata = 0;
        int resp = 0; /* OKAY */
        if (is_write && addr == 0x00) {
            dpi_bridge_set_irq(0, 1);
            high++;
        } else if (is_write && addr == 0x04) {
            dpi_bridge_set_irq(0, 0);
            low++;
        } else if (!is_write && addr == 0x08) {
            rdata = 0x12345678ll;
            reads++;
        } else if (is_write && addr == 0x0f004) {
            finish = 1;
            rdata = 0;
        } else if (!is_write && addr == 0x0c) {
            rdata = (long long)dpi_bridge_get_sv_signal(56);
        } else {
            /* Unexpected proxy access: report but respond OKAY to avoid hang. */
            fprintf(stderr, "IRQ_RACE_RESPONDER: unexpected off=0x%x wr=%d size=%d\n",
                    addr, is_write, size);
        }
        dpi_bridge_rsp(0, seq, rdata, resp);
    }
    if (timed_out) {
        printf("IRQ_RACE_RESPONDER: FAIL timeout high=%lu low=%lu reads=%lu\n",
               high, low, reads);
        fflush(stdout);
        return 1;
    }
    printf("IRQ_RACE_RESPONDER: PASS high=%lu low=%lu reads=%lu final=%d\n",
           high, low, reads, dpi_bridge_get_sv_signal(56));
    fflush(stdout);
    return 0;
}
