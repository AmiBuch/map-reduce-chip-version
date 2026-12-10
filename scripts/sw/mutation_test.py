#!/usr/bin/env python3
"""
mutation_test.py -- show that the checks can fail.

Each mutant copies sw/ to a temporary folder, applies one source change, builds it,
and runs the ISS (4 cores, rand:50). A mutant is "killed" if the build check or the
ISS reports a failure. The project sources are never changed.
A golden-file mutant flips one word of golden.mem (in the temp folder).
Exit 0 only if every mutant is killed and the unmutated control passes.
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
IMAGE = "coderkalyan/ece552-tools:latest"

# (name, job, file, old, new, expected detector)
MUTANTS = [
    ("control (no change)", "wordcount", None, None, None, "none"),
    ("wc: cached slot store (R3)", "wordcount", "wordcount/wordcount.c",
     "uc_store(slot + 4 * b, count[b]);",
     "*(volatile u32 *)(slot + 4 * b) = count[b];", "ISS rule"),
    ("wc: map reads own slot (R4)", "wordcount", "wordcount/wordcount.c",
     "uc_store(slot + 4 * b, count[b]);",
     "uc_store(slot + 4 * b, count[b] + (uc_load(slot) & 0));", "ISS rule"),
    ("wc: uncached sb to slot", "wordcount", "wordcount/wordcount.c",
     "uc_store(slot + 4 * b, count[b]);",
     "*(volatile unsigned char *)((slot + 4 * b) | UNCACHED) = count[b];", "ISS rule"),
    ("wc: writes one word past slot (R2)", "wordcount", "wordcount/wordcount.c",
     "uc_store(slot + 4 * b, count[b]);",
     "uc_store(slot + 4 * b, count[b]);\n    uc_store(slot + 4 * NBUCKET, 0);", "ISS rule"),
    ("wc: skips zero buckets (R5)", "wordcount", "wordcount/wordcount.c",
     "uc_store(slot + 4 * b, count[b]);",
     "if (count[b]) uc_store(slot + 4 * b, count[b]);", "ISS R5"),
    ("wc: counts uninitialized (stale stack)", "wordcount", "wordcount/wordcount.c",
     "        count[b] = 0;\n", "        (void)0;\n", "golden"),
    ("wc: no partial-word skip (boundary rule)", "wordcount", "wordcount/wordcount.c",
     "if (p > 0 && p < end && is_word_char(text[p - 1]))",
     "if (0)", "golden"),
    ("wc: reduce reads 31 map slots", "wordcount", "wordcount/wordcount.c",
     "for (u32 m = 0; m < NMAP; m++)", "for (u32 m = 1; m < NMAP; m++)", "golden"),
    ("wc: reduce reads cached (R6)", "wordcount", "wordcount/wordcount.c",
     "sum += uc_load(a);", "sum += *(volatile u32 *)a;", "ISS rule"),
    ("wc: mutable global (R7)", "wordcount", "wordcount/wordcount.c",
     "static inline u32 is_word_char", "u32 g_calls;\nstatic inline u32 is_word_char", "build"),
    ("wc: multiply (R8)", "wordcount", "wordcount/wordcount.c",
     "h = (h << 5) + h + c;", "h = h * c + 5381u;", "build"),     # variable multiply
    ("wc: fence instruction", "wordcount", "wordcount/wordcount.c",
     "u32 slot = slot_addr(0, index);", "__asm__ volatile(\"fence\");\n    u32 slot = slot_addr(0, index);",
     "build"),
    ("wc: ecall instruction", "wordcount", "wordcount/wordcount.c",
     "u32 slot = slot_addr(0, index);", "__asm__ volatile(\"ecall\");\n    u32 slot = slot_addr(0, index);",
     "build"),
    ("sort: r=3 upper bound 255", "sort", "sort/sort.c",
     "(r == 3) ? CHUNK :", "(r == 3) ? CHUNK - 1 :", "ISS R5"),   # short list: R5 fires first
    ("sort: merge uses <= (still correct, unstable)", "sort", "sort/sort.c",
     "if (y < x)", "if (y <= x)", "none"),
    ("sort: merge picks larger", "sort", "sort/sort.c",
     "head[j] < bv)", "head[j] > bv)", "golden"),
    ("sort: count word off by one", "sort", "sort/sort.c",
     "uc_store(out, total);", "uc_store(out, total + 1);", "golden"),
    ("golden.mem: one word flipped", "sort", "GOLDEN", None, None, "golden"),
]


def sh(cmd, cwd):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, shell=True)


def main():
    killed_all = True
    tmp = tempfile.mkdtemp(prefix="wpsw_mut_")
    try:
        for name, job, path, old, new, detector in MUTANTS:
            d = os.path.join(tmp, "sw")
            shutil.rmtree(d, ignore_errors=True)
            shutil.copytree(os.path.join(ROOT, "sw"), d,
                            ignore=shutil.ignore_patterns("build"))
            data = os.path.join(ROOT, "ref", "data", job, "skewed")
            golden = os.path.join(data, "golden.mem")
            if path == "GOLDEN":
                lines = open(golden).read().splitlines()
                a, w = lines[5000].split()
                lines[5000] = "%s %08x" % (a, int(w, 16) ^ 0x10)
                golden = os.path.join(tmp, "golden_mut.mem")
                open(golden, "w").write("\n".join(lines) + "\n")
            elif path:
                f = os.path.join(d, path)
                src = open(f).read()
                assert src.count(old) == 1, (name, old)
                open(f, "w").write(src.replace(old, new))
            b = sh("make -s build/%s/program.mem" % job, d)
            if b.returncode != 0:
                got = "build"
                detail = [l for l in (b.stdout + b.stderr).splitlines()
                          if "FAILED" in l or "error" in l.lower() or "<-" in l][:2]
            else:
                r = sh("%s %s/ref/iss.py --program build/%s/program.mem --input %s/input.mem "
                       "--golden %s --cores 4 --sched rand:50 --seed 2"
                       % (sys.executable, ROOT, job, data, golden), d)
                out = r.stdout + r.stderr
                if r.returncode == 0:
                    got, detail = "none", []
                elif "R5:" in out:
                    got = "ISS R5"
                    detail = [l for l in out.splitlines() if "ERROR" in l][:1]
                elif "ERROR" in out:
                    got = "ISS rule"
                    detail = [l for l in out.splitlines() if "ERROR" in l][:1]
                else:
                    got = "golden"
                    detail = [l for l in out.splitlines() if "MISMATCH" in l][:1] + \
                        [out.splitlines()[0].split("mismatches=")[-1]]
            ok = got == detector
            killed_all &= ok
            print("%-4s %-46s expected %-9s got %-9s %s" % ("ok" if ok else "BAD", name,
                                                          detector, got,
                                                          " | ".join(x.strip()[:90] for x in detail)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("MUTATION TEST %s" % ("PASS" if killed_all else "FAIL"))
    return 0 if killed_all else 1


if __name__ == "__main__":
    sys.exit(main())
