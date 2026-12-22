/* Shared attach path for the signal and performance test peers. */
#ifndef MOCK_PEER_H
#define MOCK_PEER_H

#include "bridge_abi.h"
#include <fcntl.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static double mock_now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static BridgeHeader *mock_attach(const char *path, unsigned dev, double deadline)
{
    BridgeHeader *h = NULL;
    while (mock_now_s() < deadline) {
        if (!h) {
            struct stat st;
            int fd = open(path, O_RDWR);
            if (fd < 0) {
                usleep(500);
                continue;
            }
            if (fstat(fd, &st) < 0) {
                perror("fstat");
                close(fd);
                return NULL;
            }
            /* The creator may still be between open and ftruncate. */
            if (!st.st_size) {
                close(fd);
                usleep(500);
                continue;
            }
            if (st.st_size != sizeof(*h)) {
                fprintf(stderr, "%s: wrong bridge file size for ABI v%u\n", path, BRIDGE_VERSION);
                close(fd);
                return NULL;
            }
            h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            close(fd);
            if (h == MAP_FAILED) {
                perror("mmap");
                return NULL;
            }
        }
        if (__atomic_load_n(&h->ready, __ATOMIC_ACQUIRE) == 1) {
            if (h->magic == BRIDGE_MAGIC && h->version == BRIDGE_VERSION &&
                h->struct_size == sizeof(*h) && dev < h->n_dev && dev < BRIDGE_MAX_DEV)
                return h;
            fprintf(stderr, "%s: incompatible bridge header or device\n", path);
            munmap(h, sizeof(*h));
            return NULL;
        }
        usleep(200);
    }
    if (h) munmap(h, sizeof(*h));
    fprintf(stderr, "%s: timeout waiting for bridge ready\n", path);
    return NULL;
}
#endif
