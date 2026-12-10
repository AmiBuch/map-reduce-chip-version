#!/usr/bin/env python3
"""
gen_inputs.py -- deterministic, seeded input and golden files for both jobs.

Writes ref/data/<job>/<variant>/{input.mem, golden.mem, meta.json}:
  input.mem  : SPEC 11 format, 16384 words (the full 64 KB input region, zero padded)
  golden.mem : "<hex byte address> <hex word>" for every map-slot and reduce-slot word
  meta.json  : seed, sizes, task ranges and a short description

Variants:
  wordcount/uniform : ~32 KB Zipf text, 32 equal byte ranges
  wordcount/skewed  : same text, tasks 0,4,8,12 (all home core 0) are 4x longer
  wordcount/edge    : short text with a very long word, zero-length tasks,
                      ranges that cut words, and a text that ends inside a word
  sort/uniform      : 4096 uniform random 32-bit values
  sort/skewed       : top-2-bit classes 55/25/15/5 %, many duplicates
  sort/edge         : boundary values, duplicates, class 2 empty
Usage: gen_inputs.py [--seed N] [--out DIR]
"""
import argparse
import json
import os
import random
import string

import golden

INPUT_BYTES = 0x10000


def write_mem(path, data: bytes, nbytes=INPUT_BYTES):
    assert len(data) <= nbytes, (path, len(data))
    data = data + bytes(nbytes - len(data))
    with open(path, "w") as f:
        for i in range(0, nbytes, 4):
            f.write("%08x\n" % int.from_bytes(data[i:i + 4], "little"))


def write_golden(path, gold):
    with open(path, "w") as f:
        for a in sorted(gold):
            f.write("%08x %08x\n" % (a, gold[a]))


# ---------------- word count ----------------
def make_vocab(rng, n=300):
    vocab = set()
    while len(vocab) < n:
        k = rng.choice([2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 11])
        vocab.add("".join(rng.choice(string.ascii_lowercase) for _ in range(k)))
    return sorted(vocab)


def make_text(rng, target=32 * 1024):
    vocab = make_vocab(rng)
    rng.shuffle(vocab)
    weights = [1.0 / (k + 1) ** 1.1 for k in range(len(vocab))]   # Zipf, s = 1.1
    out, line = [], 0
    size = 0
    while True:
        w = rng.choices(vocab, weights)[0]
        r = rng.random()
        if r < 0.06:
            w += rng.choice([",", ".", ";", "'s", "-", "2"])      # separators and digits
        line += 1
        sep = "\n" if line >= rng.randint(9, 14) else " "
        if sep == "\n":
            line = 0
        piece = w + sep
        if size + len(piece) > target:
            break
        out.append(piece)
        size += len(piece)
    return "".join(out).encode()


def wc_input(text: bytes, ranges):
    assert len(ranges) == golden.WC_NMAP
    hdr = [golden.WC_MAGIC, golden.WC_NMAP, len(text), golden.WC_TEXT_OFF]
    for s, l in ranges:
        hdr += [s, l]
    blob = b"".join(x.to_bytes(4, "little") for x in hdr)
    assert len(blob) <= golden.WC_TEXT_OFF
    blob += bytes(golden.WC_TEXT_OFF - len(blob)) + text
    assert len(blob) <= INPUT_BYTES
    return blob


def split_by_weights(n, weights):
    tot = sum(weights)
    cuts, acc = [0], 0
    for w in weights:
        acc += w
        cuts.append((n * acc) // tot)
    return [(cuts[i], cuts[i + 1] - cuts[i]) for i in range(len(weights))]


def wc_variants(seed):
    rng = random.Random(seed)
    text = make_text(rng)
    uni = split_by_weights(len(text), [1] * 32)
    long_tasks = (0, 4, 8, 12)
    sk = split_by_weights(len(text), [4 if i in long_tasks else 1 for i in range(32)])

    # edge: long word across several tasks, empty tasks, text ending inside a word
    erng = random.Random(seed + 7)
    etext = (b"ab cd" + b" " + b"z" * 1500 + b" " + make_text(erng, 3000)
             + b"..a.b.c\n\nqq" + b"x" * 40)
    n = len(etext)
    cuts = sorted(set([0, n] + [erng.randrange(0, n) for _ in range(24)]
                      + [5, 6, 7, 300, 300, 301, n - 1]))
    ranges = [(cuts[i], cuts[i + 1] - cuts[i]) for i in range(len(cuts) - 1)]
    while len(ranges) < 32:
        ranges.append((erng.randrange(0, n + 1), 0))                 # zero-length tasks
    ranges = ranges[:32]
    erng.shuffle(ranges)
    ranges[31] = (n - 5, 100)          # runs past the text end (one range is lost: allowed)
    return {
        "uniform": (text, uni, "32 equal byte ranges of a Zipf text"),
        "skewed": (text, sk, "tasks 0,4,8,12 (home core 0) have 4x weight"),
        "edge": (etext, ranges, "long word over tasks, empty tasks, overlap/past-end ranges"),
    }


# ---------------- sort ----------------
def sort_variants(seed):
    rng = random.Random(seed + 1000)
    uni = [rng.getrandbits(32) for _ in range(golden.SORT_N)]
    sk = []
    pool = [rng.getrandbits(30) for _ in range(300)]
    for _ in range(golden.SORT_N):
        cls = rng.choices([0, 1, 2, 3], [55, 25, 15, 5])[0]
        low = rng.choice(pool) if rng.random() < 0.3 else rng.getrandbits(30)
        sk.append((cls << 30) | low)
    special = [0, 1, 0x3FFFFFFF, 0x40000000, 0x40000001, 0x7FFFFFFF,
               0xC0000000, 0xFFFFFFFE, 0xFFFFFFFF]
    edge = []
    for _ in range(golden.SORT_N):
        r = rng.random()
        if r < 0.3:
            edge.append(rng.choice(special))
        elif r < 0.5:
            edge.append(0xC0000000 | rng.getrandbits(3))
        else:
            edge.append(rng.choice([0, 1, 3]) << 30 | rng.getrandbits(30))
    edge[0:256] = sorted(edge[0:256], reverse=True)                 # one reversed chunk
    edge[256:512] = [0x40000000] * 256                              # one constant chunk
    return {
        "uniform": (uni, "uniform random values"),
        "skewed": (sk, "classes 0..3 with weights 55/25/15/5, 30% from a 300-value pool"),
        "edge": (edge, "boundary values, duplicates, class 2 empty, reversed and constant chunks"),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=552)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "data"))
    a = ap.parse_args()

    for name, (text, ranges, desc) in wc_variants(a.seed).items():
        d = os.path.join(a.out, "wordcount", name)
        os.makedirs(d, exist_ok=True)
        blob = wc_input(text, ranges)
        gold = golden.wc_golden(blob)
        write_mem(os.path.join(d, "input.mem"), blob)
        write_golden(os.path.join(d, "golden.mem"), gold)
        lens = [l for _, l in ranges]
        meta = dict(job="wordcount", variant=name, seed=a.seed, desc=desc,
                    text_bytes=len(text), total_words=golden.wc_total_words(text),
                    ranges=ranges, golden_words=len(gold),
                    task_bytes_min=min(lens), task_bytes_max=max(lens))
        json.dump(meta, open(os.path.join(d, "meta.json"), "w"), indent=1)
        print("wordcount/%-8s text %5d B, %5d words, task bytes %d..%d, %d golden words"
              % (name, len(text), meta["total_words"], min(lens), max(lens), len(gold)))

    for name, (vals, desc) in sort_variants(a.seed).items():
        d = os.path.join(a.out, "sort", name)
        os.makedirs(d, exist_ok=True)
        blob = b"".join(v.to_bytes(4, "little") for v in vals)
        gold = golden.sort_golden(vals)
        write_mem(os.path.join(d, "input.mem"), blob)
        write_golden(os.path.join(d, "golden.mem"), gold)
        cls = [sum(1 for v in vals if v >> 30 == r) for r in range(4)]
        meta = dict(job="sort", variant=name, seed=a.seed, desc=desc,
                    class_counts=cls, golden_words=len(gold))
        json.dump(meta, open(os.path.join(d, "meta.json"), "w"), indent=1)
        print("sort/%-13s class counts %s, %d golden words" % (name, cls, len(gold)))


if __name__ == "__main__":
    main()
