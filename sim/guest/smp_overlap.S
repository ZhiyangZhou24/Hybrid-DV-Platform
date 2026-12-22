/*
 * smp_overlap.S - two-core QEMU MMIO overlap test.
 * CPU0 starts CPU1 via PSCI CPU_ON, then both issue reads to distinct
 * axi-proxy offsets (0 and 8).  The external responder holds both requests
 * and returns responses in reverse order.
 */
    .section .text.boot, "ax"
    .global _start
_start:
    /* Start CPU1: PSCI_CPU_ON_64(1, cpu1, 0) */
    ldr     x0, =0xc4000003
    mov     x1, #1
    adr     x2, cpu1
    mov     x3, #0
    hvc     #0
    mov     x9, x0                  /* PSCI return status */

    /* CPU0 MMIO read at offset 0 */
    ldr     x4, =0x0e000000
    ldr     w5, [x4]
    ldr     x6, =val0
    str     w5, [x6]

    /* Wait for CPU1 completion flag */
wait_cpu1:
    ldr     x6, =flag1
    ldar    w7, [x6]
    cbz     w7, wait_cpu1
    dmb     sy

    ldr     x6, =val1
    ldr     w10, [x6]

    /* Check PSCI status and both read values */
    cbnz    x9, fail
    ldr     x6, =val0
    ldr     w7, [x6]
    ldr     x12, =0x11111111
    cmp     w7, w12
    b.ne    fail
    ldr     x6, =val1
    ldr     w7, [x6]
    ldr     x12, =0x22222222
    cmp     w7, w12
    b.ne    fail

    ldr     x6, =pass_msg
    b       uart_print

fail:
    ldr     x6, =fail_msg

uart_print:
    ldr     x1, =0x09000000
1:
    ldrb    w2, [x6], #1
    cbz     w2, 2f
    ldr     w3, [x1, #0x18]
    tbnz    w3, #5, 1b
    str     w2, [x1]
    b       1b
2:
    wfe
    b       2b

cpu1:
    mov     x4, #0x0e000000
    ldr     w5, [x4, #8]
    ldr     x6, =val1
    str     w5, [x6]
    ldr     x6, =flag1
    mov     w7, #1
    dmb     sy
    stlr    w7, [x6]
    dsb     sy
1:
    wfe
    b       1b

    .section .rodata
pass_msg:
    .asciz  "SMP PASS\n"
fail_msg:
    .asciz  "SMP FAIL\n"

    .section .data
    .align  3
flag1:
    .word   0
val0:
    .word   0
val1:
    .word   0
