/*
 * start.S - minimal AArch64 bare-metal entry for the M2/M3 platform test.
 * Selects SP_EL1 (so exceptions from current EL use the same valid stack),
 * sets up a stack inside the virt machine RAM and calls main().
 */
    .section .text.boot, "ax"
    .global _start
_start:
    msr     spsel, #1              /* use SP_EL1 at EL1 */
    ldr     x0, =0x47e00000        /* stack top inside >=128 MiB configurable RAM */
    mov     sp, x0
    bl      main
1:  wfe
    b       1b
