/*
 * wordcount.c -- word count job (2 phases).
 *
 * Input region (0x1_0000), header words:
 *   [0] magic 0x57435431 ("WCT1")   [1] number of map tasks (must be 32)
 *   [2] text length in bytes         [3] text byte offset from 0x1_0000 (0x200)
 *   [4+2i] start of map task i (byte offset into the text)
 *   [5+2i] length of map task i (bytes)
 * The generator sets the task ranges. So a skewed split needs no recompile.
 *
 * Word rule:
 *   A word character is a byte in 'a'..'z'. Every other byte is a separator.
 *   Bytes at text offsets >= text length are separators.
 *   A word is a maximal run of word characters.
 *   A word belongs to the task whose range [start, start+len) holds its FIRST byte.
 *   So a task skips a partial word at its start, and reads past its end to finish its last word.
 *   start and end are clamped to the text length.
 *
 * Hash (no multiply): djb2, h = 5381; h = (h << 5) + h + c.
 * Bucket: (h ^ h>>8 ^ h>>16 ^ h>>24) & 0xFF.
 *
 * Heartbeats (SPEC C36): map every 256 text bytes (also inside a long word) and once
 * before the slot copy; reduce every 16 buckets. Gaps stay below about 4 000 instructions.
 *
 * Phase 0 (map, 32 tasks): count words per bucket in 256 words of scratch,
 *   then copy them to slot i (1 KB at 0x2_0000 + i*0x400).
 * Phase 1 (reduce, 4 tasks): task r writes 64 words to slot r (256 B at 0x2_8000 + r*0x100):
 *   word b = sum over all map slots m of map slot m word (64r + b).
 */
#include "job.h"

#define WC_MAGIC     0x57435431u
#define NMAP         32u
#define NBUCKET      256u
#define NREDUCE      4u
#define BUCKETS_PER_REDUCE (NBUCKET / NREDUCE)
#define HB_BYTES     256u   /* map: heartbeat every 256 bytes of text */
#define HB_BUCKETS   16u    /* reduce: heartbeat every 16 buckets */

const struct job_config JOB = {
    .ntasks   = { NMAP,        NREDUCE,     0, 0 },
    .outbase  = { 0x00020000u, 0x00028000u, 0, 0 },
    .slotlog2 = { 10,          8,           0, 0 },
};

static inline u32 is_word_char(u32 c)
{
    return (c - 'a') < 26u;
}

static void map_task(u32 index)
{
    const u32 *hdr = (const u32 *)INPUT_BASE;   /* cached reads of the input region */
    u32 count[NBUCKET];
    for (u32 b = 0; b < NBUCKET; b++)
        count[b] = 0;

    u32 text_len = hdr[2];
    const unsigned char *text = (const unsigned char *)(INPUT_BASE + hdr[3]);
    u32 p   = hdr[4 + 2 * index];
    u32 end = p + hdr[5 + 2 * index];
    if (end > text_len) end = text_len;
    if (p > text_len)   p = text_len;

    u32 next_hb = p + HB_BYTES;
    /* lim = min(next_hb, text_len): one compare per byte covers both tests */
    u32 lim = next_hb < text_len ? next_hb : text_len;
    /* skip a partial word: it belongs to the task where it starts */
    if (p > 0 && p < end && is_word_char(text[p - 1])) {
        while (p < end && is_word_char(text[p])) {
            p++;
            if (p >= next_hb) { heartbeat(); next_hb += HB_BYTES; }
        }
        lim = next_hb < text_len ? next_hb : text_len;
    }
    while (p < end) {
        if (p >= next_hb) {
            heartbeat();
            next_hb += HB_BYTES;
            lim = next_hb < text_len ? next_hb : text_len;
        }
        u32 c = text[p];
        if (!is_word_char(c)) {
            p++;
            continue;
        }
        u32 h = 5381u;
        do {
            h = (h << 5) + h + c;
            p++;
            if (p >= lim) {
                if (p >= text_len)
                    break;
                heartbeat();        /* inside a long word */
                next_hb += HB_BYTES;
                lim = next_hb < text_len ? next_hb : text_len;
            }
            c = text[p];
        } while (is_word_char(c));
        u32 b = (h ^ (h >> 8) ^ (h >> 16) ^ (h >> 24)) & 0xFFu;
        count[b]++;
    }

    heartbeat();
    u32 slot = slot_addr(0, index);
    for (u32 b = 0; b < NBUCKET; b++)
        uc_store(slot + 4 * b, count[b]);
}

static void reduce_task(u32 index)
{
    u32 src  = slot_addr(0, 0) + 4 * BUCKETS_PER_REDUCE * index;
    u32 dst  = slot_addr(1, index);
    u32 step = 1u << JOB.slotlog2[0];
    for (u32 b = 0; b < BUCKETS_PER_REDUCE; b++) {
        if ((b & (HB_BUCKETS - 1)) == 0)
            heartbeat();
        u32 sum = 0;
        u32 a = src + 4 * b;
        for (u32 m = 0; m < NMAP; m++) {
            sum += uc_load(a);
            a += step;
        }
        uc_store(dst + 4 * b, sum);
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
