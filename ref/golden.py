#!/usr/bin/env python3
"""
golden.py -- independent Python models of the two jobs (not derived from the binary).

Each function returns {ram_byte_address: expected_word} for the map-phase slots
and the reduce-phase slots. Constants repeat the job definitions in sw/*/ on purpose:
the two sides must agree, and a mismatch shows up in the ISS check.

Word count rule (see sw/wordcount/wordcount.c and docs/wp_sw_report.md):
  word character = byte in 'a'..'z'; bytes at offsets >= text length are separators;
  a word belongs to the task whose byte range holds its first byte;
  djb2 hash h = h*33 + c (mod 2^32), h0 = 5381; bucket = fold of the 4 hash bytes by XOR.
Sort rule: map task i sorts chunk i (256 values); reduce task r writes
  [count][sorted values v with v >> 30 == r].
"""
M32 = 0xFFFFFFFF

# ---------------- word count ----------------
WC_MAGIC = 0x57435431
WC_NMAP = 32
WC_NBUCKET = 256
WC_NREDUCE = 4
WC_TEXT_OFF = 0x200
WC_MAP_BASE, WC_MAP_LOG2 = 0x20000, 10
WC_RED_BASE, WC_RED_LOG2 = 0x28000, 8


def wc_bucket(word: bytes) -> int:
    h = 5381
    for c in word:
        h = (h * 33 + c) & M32
    return (h ^ (h >> 8) ^ (h >> 16) ^ (h >> 24)) & 0xFF


def wc_words_starting_in(text: bytes, start: int, end: int):
    """Words (maximal runs of a-z) whose first byte is in [start, end)."""
    n = len(text)
    start, end = min(start, n), min(end, n)
    isw = lambda i: 0 <= i < n and 97 <= text[i] <= 122
    out = []
    for p in range(start, end):
        if isw(p) and not isw(p - 1):
            q = p
            while isw(q):
                q += 1
            out.append(text[p:q])
    return out


def wc_parse(input_bytes: bytes):
    w = lambda k: int.from_bytes(input_bytes[4 * k:4 * k + 4], "little")
    assert w(0) == WC_MAGIC and w(1) == WC_NMAP
    text_len, text_off = w(2), w(3)
    assert text_off == WC_TEXT_OFF
    text = input_bytes[text_off:text_off + text_len]
    ranges = [(w(4 + 2 * i), w(5 + 2 * i)) for i in range(WC_NMAP)]
    return text, ranges


def wc_golden(input_bytes: bytes):
    text, ranges = wc_parse(input_bytes)
    maps = []
    for start, length in ranges:
        counts = [0] * WC_NBUCKET
        for word in wc_words_starting_in(text, start, start + length):
            counts[wc_bucket(word)] += 1
        maps.append(counts)
    gold = {}
    for i, counts in enumerate(maps):
        for b, v in enumerate(counts):
            gold[WC_MAP_BASE + (i << WC_MAP_LOG2) + 4 * b] = v
    per = WC_NBUCKET // WC_NREDUCE
    for r in range(WC_NREDUCE):
        for b in range(per):
            gold[WC_RED_BASE + (r << WC_RED_LOG2) + 4 * b] = \
                sum(m[per * r + b] for m in maps) & M32
    return gold


def wc_total_words(text: bytes) -> int:
    return len(wc_words_starting_in(text, 0, len(text)))


# ---------------- sort ----------------
SORT_N, SORT_CHUNK, SORT_NREDUCE = 4096, 256, 4
SORT_MAP_BASE, SORT_MAP_LOG2 = 0x20000, 10
SORT_RED_BASE, SORT_RED_LOG2 = 0x24000, 14


def sort_golden(values):
    assert len(values) == SORT_N
    gold = {}
    for i in range(SORT_N // SORT_CHUNK):
        chunk = sorted(values[i * SORT_CHUNK:(i + 1) * SORT_CHUNK])
        for k, v in enumerate(chunk):
            gold[SORT_MAP_BASE + (i << SORT_MAP_LOG2) + 4 * k] = v
    allsorted = sorted(values)
    for r in range(SORT_NREDUCE):
        part = [v for v in allsorted if v >> 30 == r]
        assert len(part) + 1 <= (1 << SORT_RED_LOG2) // 4, "reduce slot overflow"
        base = SORT_RED_BASE + (r << SORT_RED_LOG2)
        gold[base] = len(part)
        for k, v in enumerate(part):
            gold[base + 4 + 4 * k] = v
    return gold
