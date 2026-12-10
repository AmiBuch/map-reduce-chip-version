#!/usr/bin/env python3
"""WP-CORE self-check: prove that the tests can fail.

For each mutation, copy rtl/core/*.v to a scratch directory, apply ONE
one-line change to cache.v, then run regress.py and uc_tests.py on the copy.
The original rtl/core files are not touched. A mutation is "caught" when at
least one of the two test sets fails. Exit code 0 only if every mutation is
caught by the test set named in its "expect" field.
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
MUTATIONS = [
    # (name, old line fragment, new line fragment, test set that must catch it)
    ("M1 FIFO full at 1 entry (timing only, UNCACHED_EN=0 path)",
     "wire store_ready = (pending_count < 2) || dequeue;",
     "wire store_ready = (pending_count < 1) || dequeue;", "regress"),
    ("M2 read hit marks the wrong way as NMRU (UNCACHED_EN=0 path)",
     "nmru[req_set] <= hit0; //if hit0 then mark way 1 as nmru",
     "nmru[req_set] <= ~hit0; //if hit0 then mark way 1 as nmru", "regress"),
    ("M6 refill does not start on the miss cycle (timing only, UNCACHED_EN=0 path)",
     "o_mem_ren = (miss || uc_load) && ~has_pending && port_ready;",
     "o_mem_ren = uc_load && ~has_pending && port_ready;", "regress"),
    ("M7 sub-word store merge keeps the wrong bytes (UNCACHED_EN=0 path)",
     "wire [31:0] merged_word = (cached_word & ~byte_mask) | (i_req_wdata & byte_mask);",
     "wire [31:0] merged_word = (cached_word & byte_mask) | (i_req_wdata & byte_mask);",
     "regress"),
    ("M3 uncached store also writes the cache arrays",
     "if(accept_store && !uc) begin",
     "if(accept_store) begin", "uc"),
    ("M4 uncached load returns the cached word, not the held response",
     "assign o_res_rdata = uc_hold ? uc_rdata : cached_word;",
     "assign o_res_rdata = cached_word;", "uc"),
    ("M5 uncached load does not wait for its response",
     "nextState = i_mem_valid ? IDLE : UC_READ;",
     "nextState = IDLE;", "uc"),
]


def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    last = [l for l in r.stdout.splitlines() if l.startswith(("comparisons:", "runs:"))]
    return r.returncode, (last[-1] if last else r.stdout[-300:] + r.stderr[-300:])


def main():
    all_ok = True
    for name, old, new, expect in MUTATIONS:
        tmp = tempfile.mkdtemp(prefix="wpcore_mut_")
        for f in os.listdir(os.path.join(ROOT, "rtl/core")):
            if f.endswith(".v"):
                shutil.copy(os.path.join(ROOT, "rtl/core", f), tmp)
        p = os.path.join(tmp, "cache.v")
        src = open(p).read()
        if src.count(old) != 1:
            print("%s: mutation site not found exactly once" % name)
            all_ok = False
            continue
        open(p, "w").write(src.replace(old, new))
        rc_r, s_r = run([sys.executable, os.path.join(ROOT, "scripts/core/regress.py"),
                         "--core", tmp])
        rc_u, s_u = run([sys.executable, os.path.join(ROOT, "scripts/core/uc_tests.py"),
                         "--core", tmp])
        caught = {"regress": rc_r != 0, "uc": rc_u != 0}
        ok = caught[expect]
        all_ok &= ok
        print("%s\n   regress: %s  [%s]\n   uc_tests: %s  [%s]\n   -> %s" % (
            name, "CAUGHT" if caught["regress"] else "passed", s_r,
            "CAUGHT" if caught["uc"] else "passed", s_u,
            "OK (caught by %s)" % expect if ok else "NOT CAUGHT by %s" % expect))
        shutil.rmtree(tmp, ignore_errors=True)
    print("RESULT: %s" % ("PASS" if all_ok else "FAIL"))
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
