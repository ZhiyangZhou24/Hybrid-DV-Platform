/* smp_responder.c - SV-side bridge stub holding two QEMU SMP MMIO requests
 * and returning responses in reverse order. */
#include "dpi_bridge.h"
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    int seq;
    int addr;
    int size;
    int is_write;
    long long wdata;
} Req;

static volatile sig_atomic_t timed_out;
static void on_alarm(int sig) { (void)sig; timed_out = 1; }

static uint64_t expected_value(int addr)
{
    if (addr == 0) return 0x11111111ull;
    if (addr == 8) return 0x22222222ull;
    return 0xdeadbeefull;
}

int main(int argc, char **argv)
{
    Req req[2];
    int n = 0;
    int fails = 0;
    const char *shm = argc > 1 ? argv[1] : "/dev/shm/uvm_bridge_smp";

    signal(SIGALRM, on_alarm);
    alarm(10);
    if (dpi_bridge_attach(shm, 0) != 0) {
        fprintf(stderr, "SMP_RESPONDER: FAIL attach %s\n", shm);
        return 1;
    }
    if (dpi_bridge_ready(0) != 0) {
        fprintf(stderr, "SMP_RESPONDER: FAIL ready\n");
        return 1;
    }
    printf("SMP_RESPONDER_READY\n");
    fflush(stdout);

    while (n < 2 && !timed_out) {
        Req r;
        if (dpi_bridge_poll(0, &r.seq, &r.addr, &r.size, &r.is_write,
                            &r.wdata) != 0) {
            req[n] = r;
            printf("req%0d seq=%d addr=%d size=%d wr=%d\n",
                   n, r.seq, r.addr, r.size, r.is_write);
            fflush(stdout);
            n++;
        } else {
            usleep(1000);
        }
    }
    if (n != 2) {
        printf("SMP_RESPONDER: FAIL only %0d request(s) seen (lockless IO/dual-core overlap failed)\n", n);
        fflush(stdout);
        return 1;
    }
    if (req[0].addr == req[1].addr) {
        printf("SMP_RESPONDER: FAIL duplicate address %d\n", req[0].addr);
        fflush(stdout);
        return 1;
    }
    if (req[0].seq == req[1].seq) {
        printf("SMP_RESPONDER: FAIL duplicate seq %d\n", req[0].seq);
        fflush(stdout);
        fails++;
    }

    /* Reverse-order responses: newest request first. */
    printf("reverse rsp: seq=%d addr=%d then seq=%d addr=%d\n",
           req[1].seq, req[1].addr, req[0].seq, req[0].addr);
    fflush(stdout);
    dpi_bridge_rsp(0, req[1].seq, (long long)expected_value(req[1].addr), 0);
    usleep(100000);
    dpi_bridge_rsp(0, req[0].seq, (long long)expected_value(req[0].addr), 0);
    usleep(300000);

    if (fails == 0)
        printf("SMP_RESPONDER: PASS\n");
    else
        printf("SMP_RESPONDER: FAIL errors=%d\n", fails);
    fflush(stdout);
    return fails ? 1 : 0;
}
