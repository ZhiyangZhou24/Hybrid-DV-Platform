/*
 * vectors.S - AArch64 EL1 exception vector table + IRQ entry for the
 *             bare-metal interrupt test.
 *
 * Only the "Current EL with SPx, IRQ" vector (offset 0x280) is used;
 * everything else branches to bad_exc_entry() for diagnostics.
 */
    .section .text.vectors, "ax"
    .global vectors

    .macro ventry target
    .balign 0x80
    b \target
    .endm

    .balign 0x800
vectors:
    ventry bad_exc_entry    /* 0x000: Current EL SP0, Sync */
    ventry bad_exc_entry    /* 0x080: Current EL SP0, IRQ */
    ventry bad_exc_entry    /* 0x100: Current EL SP0, FIQ */
    ventry bad_exc_entry    /* 0x180: Current EL SP0, SError */
    ventry bad_exc_entry    /* 0x200: Current EL SPx, Sync */
    ventry irq_entry        /* 0x280: Current EL SPx, IRQ */
    ventry bad_exc_entry    /* 0x300: Current EL SPx, FIQ */
    ventry bad_exc_entry    /* 0x380: Current EL SPx, SError */
    ventry bad_exc_entry    /* 0x400: Lower EL AArch64, Sync */
    ventry bad_exc_entry    /* 0x480: Lower EL AArch64, IRQ */
    ventry bad_exc_entry    /* 0x500: Lower EL AArch64, FIQ */
    ventry bad_exc_entry    /* 0x580: Lower EL AArch64, SError */
    ventry bad_exc_entry    /* 0x600: Lower EL AArch32, Sync */
    ventry bad_exc_entry    /* 0x680: Lower EL AArch32, IRQ */
    ventry bad_exc_entry    /* 0x700: Lower EL AArch32, FIQ */
    ventry bad_exc_entry    /* 0x780: Lower EL AArch32, SError */

irq_entry:
    stp x0,  x1,  [sp, #-16]!
    stp x2,  x3,  [sp, #-16]!
    stp x4,  x5,  [sp, #-16]!
    stp x6,  x7,  [sp, #-16]!
    stp x8,  x9,  [sp, #-16]!
    stp x10, x11, [sp, #-16]!
    stp x12, x13, [sp, #-16]!
    stp x14, x15, [sp, #-16]!
    stp x16, x17, [sp, #-16]!
    stp x18, x29, [sp, #-16]!
    stp x30, x19, [sp, #-16]!
    bl  irq_handler
    ldp x30, x19, [sp], #16
    ldp x18, x29, [sp], #16
    ldp x16, x17, [sp], #16
    ldp x14, x15, [sp], #16
    ldp x12, x13, [sp], #16
    ldp x10, x11, [sp], #16
    ldp x8,  x9,  [sp], #16
    ldp x6,  x7,  [sp], #16
    ldp x4,  x5,  [sp], #16
    ldp x2,  x3,  [sp], #16
    ldp x0,  x1,  [sp], #16
    eret

bad_exc_entry:
    bl  bad_exc_handler
1:  b   1b
