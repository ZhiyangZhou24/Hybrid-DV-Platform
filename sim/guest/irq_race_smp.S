/* Secondary CPU entry for AXI-proxy IRQ sampler race test (PLAT-03). */
    .section .text.race, "ax"
    .global secondary_entry
secondary_entry:
    msr spsel, #1
    ldr x0, =0x47d00000
    mov sp, x0
    bl secondary_main
1:  wfe
    b 1b
