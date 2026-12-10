/*
 * sort.c -- parallel sort job (2 phases).
 *
 * Input region (0x1_0000): 4096 unsigned 32-bit values, no header.
 *
 * Phase 0 (map, 16 tasks): task i copies chunk i (values 256i .. 256i+255) to scratch,
 *   sorts it ascending (bottom-up merge sort, iterative, no recursion, no multiply),
 *   and writes the 256 sorted words to slot i (1 KB at 0x2_0000 + i*0x400).
 * Phase 1 (reduce, 4 tasks): task r handles the values v with (v >> 30) == r.
 *   For each map slot j it finds [lo_j, hi_j) by binary search (uncached reads):
 *     lo_j = first position with (v >> 30) >= r,  hi_j = first position with (v >> 30) > r.
 *   Then a 16-way merge writes the values in ascending order.
 *   Slot r (16 KB at 0x2_4000 + r*0x4000) = [count][v0][v1]...[v(count-1)].
 *   A slot holds at most 4095 values. The input generator guarantees this.
 * Heartbeats (SPEC C36): map after the copy-in, at the start of each merge pass and before the slot
 * copy; reduce half-way through and after the bound search, and every 16 merged values.
 * Final answer = concatenation of the element lists of reduce slots 0..3.
 */
#include "job.h"

#define NVAL     4096u
#define CHUNK    256u
#define NMAP     (NVAL / CHUNK)   /* 16 */
#define NREDUCE  4u
#define HB_MERGE 16u     /* reduce: heartbeat every 16 merged values (~2 900 instr) */

const struct job_config JOB = {
    .ntasks   = { NMAP,        NREDUCE,     0, 0 },
    .outbase  = { 0x00020000u, 0x00024000u, 0, 0 },
    .slotlog2 = { 10,          14,          0, 0 },
};

/* Merge sorted runs of width w from src to dst, for widths 1, 2, 4, ... 128.
 * Returns the buffer that holds the sorted result. */
static u32 *merge_sort(u32 *a, u32 *b)
{
    u32 *src = a, *dst = b;
    for (u32 w = 1; w < CHUNK; w <<= 1) {
        heartbeat();
        for (u32 lo = 0; lo < CHUNK; lo += 2 * w) {
            u32 i = lo, mid = lo + w, j = mid, hi = lo + 2 * w, k = lo;
            /* CHUNK is a power of two, so mid and hi never pass CHUNK */
            while (i < mid && j < hi) {
                u32 x = src[i], y = src[j];
                if (y < x) { dst[k++] = y; j++; }
                else       { dst[k++] = x; i++; }
            }
            while (i < mid) dst[k++] = src[i++];
            while (j < hi)  dst[k++] = src[j++];
        }
        u32 *t = src; src = dst; dst = t;
    }
    return src;
}

static void map_task(u32 index)
{
    u32 a[CHUNK], b[CHUNK];
    const u32 *in = (const u32 *)INPUT_BASE + (index << 8);
    for (u32 i = 0; i < CHUNK; i++)
        a[i] = in[i];
    heartbeat();
    u32 *s = merge_sort(a, b);
    heartbeat();
    u32 slot = slot_addr(0, index);
    for (u32 i = 0; i < CHUNK; i++)
        uc_store(slot + 4 * i, s[i]);
}

/* First position p in sorted map slot `base` with (v >> 30) >= key; key in 0..4. */
static u32 lower_bound_top(u32 base, u32 key)
{
    u32 lo = 0, hi = CHUNK;
    while (lo < hi) {
        u32 mid = (lo + hi) >> 1;
        if ((uc_load(base + 4 * mid) >> 30) < key)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

static void reduce_task(u32 r)
{
    u32 pos[NMAP], end[NMAP], head[NMAP], base[NMAP];
    u32 live = 0;                  /* bit j set: run j not empty */
    u32 total = 0;
    for (u32 j = 0; j < NMAP; j++) {
        if (j == NMAP / 2)
            heartbeat();
        base[j] = slot_addr(0, j);
        u32 lo = lower_bound_top(base[j], r);
        u32 hi = (r == 3) ? CHUNK : lower_bound_top(base[j], r + 1);
        pos[j] = lo;
        end[j] = hi;
        total += hi - lo;
        if (lo < hi) {
            head[j] = uc_load(base[j] + 4 * lo);
            live |= 1u << j;
        }
    }
    heartbeat();
    u32 out = slot_addr(1, r);
    uc_store(out, total);
    out += 4;
    u32 n = 0;
    while (live) {
        if ((++n & (HB_MERGE - 1)) == 0)
            heartbeat();
        u32 best = 0, bv = 0xFFFFFFFFu, found = 0;
        for (u32 j = 0; j < NMAP; j++) {
            if (((live >> j) & 1u) && (!found || head[j] < bv)) {
                bv = head[j];
                best = j;
                found = 1;
            }
        }
        uc_store(out, bv);
        out += 4;
        u32 p = pos[best] + 1;
        pos[best] = p;
        if (p < end[best])
            head[best] = uc_load(base[best] + 4 * p);
        else
            live &= ~(1u << best);
    }
}

void job_task(u32 phase, u32 index)
{
    if (phase == 0) {
        if (index < NMAP)
            map_task(index);
    } else if (phase == 1) {
        if (index < NREDUCE)
            reduce_task(index);
    }
}
