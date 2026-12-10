/*
 * mmio.h -- memory map, scheduler MMIO registers and token fields (SPEC v1.0, sections 3 and 6).
 *
 * Rules (SPEC section 10):
 *  - All MMIO accesses are 32-bit lw/sw. The volatile uint32 pointers below make GCC emit lw/sw.
 *  - Slot stores use the uncached alias (addr | 0x80000000) and sw only (R3).
 *  - Reduce tasks read earlier slots through the uncached alias (R6).
 */
#ifndef MMIO_H
#define MMIO_H

typedef unsigned int u32;

/* ---- data address map ---- */
#define IMAGE_BASE      0x00000000u
#define SCRATCH_BASE    0x00008000u
#define SCRATCH_SIZE    0x00002000u
#define INPUT_BASE      0x00010000u
#define OUTPUT_BASE     0x00020000u
#define OUTPUT_END      0x00040000u
#define UNCACHED        0x80000000u

/* ---- scheduler MMIO (offsets from 0xC000_0000) ---- */
#define MMIO_BASE       0xC0000000u
#define REG(off)        (*(volatile u32 *)(MMIO_BASE + (off)))
#define R_CORE_ID       REG(0x00)
#define R_TASK          REG(0x04)
#define R_DONE          REG(0x08)
#define R_HEARTBEAT     REG(0x0C)
#define R_PH_NTASKS(k)  REG(0x10 + 4 * (k))
#define R_PH_OUTBASE(k) REG(0x20 + 4 * (k))
#define R_PH_SLOTLOG2(k) REG(0x30 + 4 * (k))
#define R_START         REG(0x40)
#define R_PHASE         REG(0x44)
#define R_CYCLE         REG(0x48)

/* ---- token (SPEC 6.1) ---- */
#define TOK_WAIT        0xFFFFFFFEu
#define TOK_END         0xFFFFFFFFu
#define TOK_INDEX(t)    ((t) & 0xFFu)
#define TOK_EPOCH(t)    (((t) >> 8) & 0xFFu)
#define TOK_PHASE(t)    (((t) >> 16) & 0x3u)
#define TOK_MODE(t)     (((t) >> 18) & 0x3u)
#define MODE_COMMIT     0u
#define MODE_VERIFY     1u

/* ---- uncached word access ---- */
/* Store one word through the uncached alias. Always a sw. */
static inline void uc_store(u32 ram_addr, u32 v)
{
    *(volatile u32 *)(ram_addr | UNCACHED) = v;
}
/* Load one word through the uncached alias. Always a lw. */
static inline u32 uc_load(u32 ram_addr)
{
    return *(volatile u32 *)(ram_addr | UNCACHED);
}

/* ---- heartbeat (SPEC C36, D-022) ----
 * One sw to the HEARTBEAT register renews the lease of the current task.
 * The value is ignored. MMIO addresses are uncached by decode (addr[31:30] == 3).
 * The pointer is volatile, so GCC cannot remove, merge or move the store
 * across other volatile accesses (the slot stores and MMIO accesses). */
static inline void heartbeat(void)
{
#ifndef NO_HEARTBEAT   /* orchestrator: the nohb build measures heartbeat cost (RQ2) */
    R_HEARTBEAT = 0;
#endif
}

/* ---- back-off after WAIT (SPEC C37, D-023) ----
 * 64 loop steps (addi + bnez = 128 instructions), registers only, no memory access.
 * asm volatile stops GCC from deleting the empty loop. No "memory" clobber is needed. */
#define WAIT_BACKOFF_STEPS 64u
static inline void wait_backoff(void)
{
    u32 n = WAIT_BACKOFF_STEPS;
    __asm__ volatile("1: addi %0, %0, -1\n\tbnez %0, 1b" : "+r"(n));
}

#endif
