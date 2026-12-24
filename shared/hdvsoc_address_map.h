/* Generated from platform/address-map.json by scripts/gen-address-map.py. Do not edit. */
#ifndef HDVSOC_ADDRESS_MAP_H
#define HDVSOC_ADDRESS_MAP_H
#include <stdint.h>
#define HDVSOC_PLATFORM_NAME "hdvp-qemu-virt-gicv3-ns"
#define HDVSOC_ABI_VERSION 3u
#define HDVSOC_PROXY_BASE UINT64_C(0x000000000e000000)
#define HDVSOC_PROXY_SIZE UINT64_C(0x0000000000010000)
#define HDVSOC_PROXY_IRQ_SPI 48u
#define HDVSOC_PROXY_INTID 80u
#define HDVSOC_DEBUG_BASE_OFFSET UINT64_C(0x000000000000f000)
#define HDVSOC_DEBUG_SIZE UINT64_C(0x0000000000000100)
#define HDVSOC_DEBUG_FINISH_OFFSET UINT64_C(0x0000000000000004)
#define HDVSOC_RAM_BASE UINT64_C(0x0000000040000000)
#define HDVSOC_RAM_SIZE UINT64_C(0x0000000010000000)
#define HDVSOC_PL011_BASE UINT64_C(0x0000000009000000)
#define HDVSOC_PL011_SIZE UINT64_C(0x0000000000001000)
#define HDVSOC_FORWARD_ADDR_MODE_OFFSET 1u
#define HDVSOC_FORWARD_ADD_BASE_TO_BFM 0u
#define HDVSOC_REVERSE_ADDR_MODE_SYSTEM_PHYSICAL 1u
#define HDVSOC_REVERSE_MMIO_DEFAULT 0u
#define HDVSOC_REVERSE_ALLOW_PROXY_REENTRY 0u
#define HDVSOC_MAX_OUTSTANDING_PER_DIRECTION 1u
#define HDVSOC_ALIGNED_SINGLE_BEAT 1u
#define HDVSOC_DEBUG_PAGE_BEFORE_DUT 1u
#define HDVSOC_RANGE_COUNT 7u
enum { HDVSOC_RANGE_KIND_PROXY=1, HDVSOC_RANGE_KIND_RAM=2, HDVSOC_RANGE_KIND_MMIO=3,
       HDVSOC_RANGE_KIND_GIC=4, HDVSOC_RANGE_KIND_GIC_V2M=5, HDVSOC_RANGE_KIND_SECURE_RAM=6 };
enum { HDVSOC_RANGE_FLAG_REVERSE_DEFAULT=1u, HDVSOC_RANGE_FLAG_REVERSE_OPT_IN=2u,
       HDVSOC_RANGE_FLAG_INCOMPATIBLE_IF_ENABLED=4u };
typedef struct HDVSocRange {
    const char *name;
    uint64_t base;
    uint64_t size;
    uint8_t kind;
    uint8_t flags;
} HDVSocRange;
static const HDVSocRange hdvsoc_ranges[HDVSOC_RANGE_COUNT] = {
    {"proxy_window", UINT64_C(0x000000000e000000), UINT64_C(0x0000000000010000), 1u, 0u},
    {"guest_ram", UINT64_C(0x0000000040000000), UINT64_C(0x0000000010000000), 2u, 1u},
    {"pl011", UINT64_C(0x0000000009000000), UINT64_C(0x0000000000001000), 3u, 2u},
    {"gic_dist", UINT64_C(0x0000000008000000), UINT64_C(0x0000000000010000), 4u, 0u},
    {"gic_redist", UINT64_C(0x00000000080a0000), UINT64_C(0x0000000000f60000), 4u, 0u},
    {"gic_v2m", UINT64_C(0x0000000008020000), UINT64_C(0x0000000000001000), 5u, 4u},
    {"secure_ram", UINT64_C(0x000000000e000000), UINT64_C(0x0000000001000000), 6u, 4u},
};
#define HDVSOC_REVERSE_ASYNC_ALLOWED_RAM_ONLY 1u
#define HDVSOC_REVERSE_ASYNC_RAM_BASE UINT64_C(0x0000000040000000)
#define HDVSOC_REVERSE_ASYNC_RAM_SIZE UINT64_C(0x0000000010000000)
#define HDVSOC_REVERSE_ASYNC_ALLOW_MMIO_DEFAULT 0u
static inline int hdvsoc_reverse_async_policy_allowed(uint64_t addr, uint32_t size)
{
    uint64_t end_addr;
    if (size != 1u && size != 2u && size != 4u && size != 8u) return 0;
    if ((addr & ((uint64_t)size - 1u)) != 0u) return 0;
    if (addr > UINT64_MAX - ((uint64_t)size - 1u)) return 0;
    end_addr = addr + (uint64_t)size - 1u;
    if (addr <= HDVSOC_PROXY_BASE + HDVSOC_PROXY_SIZE - 1u &&
        end_addr >= HDVSOC_PROXY_BASE) return 0;
    if (addr >= HDVSOC_REVERSE_ASYNC_RAM_BASE &&
        end_addr <= HDVSOC_REVERSE_ASYNC_RAM_BASE + HDVSOC_REVERSE_ASYNC_RAM_SIZE - 1u)
        return 1;
    return 0;
}
#define HDVSOC_REVERSE_MMIO_COUNT 1u
#define HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE UINT64_C(0x0000000009000024)
#define HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE UINT64_C(0x0000000000000004)
static inline int hdvsoc_reverse_mmio_policy_allowed(uint64_t addr, uint32_t size, int is_write, int mmio_enabled)
{
    if (!mmio_enabled) return 0;
    if (is_write != 0 && is_write != 1) return 0;
    if (size != (uint32_t)HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE) return 0;
    if (addr == HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE) return 1;
    return 0;
}
#endif /* HDVSOC_ADDRESS_MAP_H */
