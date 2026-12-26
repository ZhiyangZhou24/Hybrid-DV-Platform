/* Generated from platform config (hdvp-qemu-virt-gicv3-ns) by scripts/gen-address-map.py. Do not edit. */
#ifndef HDVSOC_PLATFORM_CONFIG_H
#define HDVSOC_PLATFORM_CONFIG_H
#include <stdint.h>
#define HDVSOC_PLATFORM_CONFIG_SCHEMA 1u
#define HDVSOC_PLATFORM_PROFILE "default"
#define HDVSOC_CPU_MODEL "cortex-a57"
#define HDVSOC_CPU_COUNT 1u
#define HDVSOC_RAM_SIZE_MIB 256u
#define HDVSOC_AXI_M_ADDR_BITS 32u
#define HDVSOC_AXI_S_ADDR_BITS 64u
#define HDVSOC_AXI_DATA_BITS 64u
#define HDVSOC_AXI_ID_BITS 4u
#define HDVSOC_BRIDGE_SIZE 4096u
#define HDVSOC_SOCKET_PATH_LIMIT 100u
#define HDVSOC_IRQ_COUNT 1u
#define HDVSOC_IRQ_SIGNAL_BASE 56u
#define HDVSOC_IRQ_EDGE_MASK 0x0u
typedef struct HDVSocIrqLine {
    const char *name;
    uint32_t spi;
    uint32_t intid;
    uint32_t signal;
    uint8_t trigger_edge;
} HDVSocIrqLine;
static const HDVSocIrqLine hdvsoc_irq_lines[HDVSOC_IRQ_COUNT] = {
    {"irq0", 48u, 80u, 56u, 0u},
};
#endif /* HDVSOC_PLATFORM_CONFIG_H */
