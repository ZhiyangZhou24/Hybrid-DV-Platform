/* CPU checks both ends of a nested, SV-initiated system bus access. */
typedef unsigned long u64;
typedef unsigned int u32;
#define CPU32(a) (*(volatile u32 *)(a))
#define CPU64(a) (*(volatile u64 *)(a))
#define PROXY 0x0e000000UL
#define RAM 0x48000000UL
#define IBRD 0x09000024UL

static int beat(u64 addr, u32 size, int write, u64 data, u32 status)
{
    CPU64(PROXY + 0x80) = addr;
    CPU64(PROXY + 0x88) = write ? data : 0;
    CPU32(PROXY + 0x90) = size | (write << 8);
    return CPU32(PROXY + 0xa0) == status &&
           CPU64(PROXY + 0x98) == (write || status ? 0 : data);
}

static int test(void)
{
    for (u32 n = 0; n < 4; n++) {
        u32 size = 1u << n;
        u64 mask = ~0UL >> (64 - 8 * size);
        u64 seed = 0x1122334455667788UL;
        u64 value = 0x8877665544332211UL & mask;
        /* Exercise upper byte lanes and verify neighboring bytes. */
        u32 shift = 8 * (8 - size);
        CPU64(RAM) = seed;
        if (!beat(RAM + 8 - size, size, 0, seed >> shift, 0)) return 1;
        if (!beat(RAM + 8 - size, size, 1, value, 0)) return 2;
        if (CPU64(RAM) != ((seed & ~(mask << shift)) | (value << shift))) return 3;
    }
    u32 saved = CPU32(IBRD);
    CPU32(IBRD) = 0x1234;
    if (!beat(IBRD, 4, 0, 0x1234, 0)) return 4;
    if (!beat(IBRD, 4, 1, 0x3456, 0) || CPU32(IBRD) != 0x3456) return 5;
    CPU32(IBRD) = saved;
    if (!beat(0x60000000, 4, 0, 0, 3)) return 6;
    if (!beat(PROXY, 4, 0, 0, 3)) return 7;
    if (!beat(RAM + 1, 4, 1, 0, 3) || !beat(RAM, 3, 0, 0, 3)) return 8;
    /* Cross the 16-entry ring boundary repeatedly after decode errors. */
    for (u32 i = 0; i < 32; i++) {
        CPU64(RAM) = 0xabcdef0000000000UL + i;
        if (!beat(RAM, 8, 0, 0xabcdef0000000000UL + i, 0)) return 9;
    }
    return 0;
}

int main(void)
{
    int rc = test();
    CPU32(PROXY + 0xf004) = rc;
    const char *s = rc ? "REVERSE FAIL\n" : "REVERSE PASS\n";
    while (*s) CPU32(0x09000000UL) = *s++;
    for (;;) asm volatile("wfi");
}
