# Fault-Tolerant Four-Core MapReduce Chip

Four copies of an RV32I processor, built by a three-person team for ECE 552 Project 7, run MapReduce jobs (word count and parallel sort) under a hardware scheduler. The job still finishes with **bit-exact output** when cores crash or slow down partway through.

- **Tier 1:** a central scheduler that hands out tasks as *leases* with *fencing epochs*. It re-queues the work of cores that stop sending *heartbeats* and lets idle cores *steal* work.
- **Tier 2:** the central scheduler is replaced by a *ring* of per-core queue units, so the chip also survives losing a piece of the scheduler.

Headline results (all in simulation): several hundred fault-injected runs, every one bit-exact, including runs where 3 of the 4 cores died. The fault-tolerance logic adds no cycles when nothing fails, and four cores run 3.8 to 3.9 times faster than one. The full write-up is [`report/report.tex`](report/report.tex).

---

## 1. What you need

Everything runs on Linux. On macOS it should work with the same tools (untested), and on Windows use WSL.

| Tool | Needed for | Required? |
| --- | --- | --- |
| **Python 3** (tested with 3.14) | every script, the instruction-set simulator, the model checker | **yes** |
| **Icarus Verilog** (`iverilog`/`vvp`, tested with 12.0; needs `-g2012` support) | all RTL simulations | **yes** |
| **matplotlib** | regenerating the report figures only | optional |
| **Docker** + image `coderkalyan/ece552-tools:latest` (RISC-V GCC 15.1) | *rebuilding* the C programs and the core's test programs | optional: compiled programs are already in `sw/build/` |
| **LaTeX** (TeX Live, MiKTeX or Overleaf) | building the report PDF | optional |
| Course validator `ece552` in `~/.local/bin/` | the "validate" step of the unit tests | optional: pass `--no-validate` |
| Original Project 7 sources | the core differential regression only | optional: pass `--orig DIR` |

The Python scripts use only the standard library, apart from matplotlib for the figures. There is nothing to `pip install` for the simulations.

**Install on Ubuntu/Debian**

```bash
sudo apt install python3 iverilog            # required
sudo apt install python3-matplotlib          # optional, figures
docker pull coderkalyan/ece552-tools:latest  # optional, rebuilding software
```

**Install on macOS (Homebrew)**

```bash
brew install python icarus-verilog
```

Then check:

```bash
iverilog -V | head -1     # Icarus Verilog version 12.0 ...
python3 --version
```

No build step is needed. The compiled programs (`sw/build/*/program.mem`) and the inputs with their expected outputs (`ref/data/<job>/<input>/`) are already in the repository.

---

## 2. Try it in five minutes

Run everything from the project root.

### a) A crash in the instruction-set simulator (about 1 second, Python only)

```bash
python3 ref/iss.py --program sw/build/wordcount/program.mem \
    --input ref/data/wordcount/uniform/input.mem \
    --golden ref/data/wordcount/uniform/golden.mem \
    --cores 4 --sched rand:50 --seed 3 --crash 2:20000 --lease 600000
```

Core 2 stops after 20 000 instructions. Expect a line starting with
`PASS cores=4 ... crash=2:20000 ... expiries=1 mismatches=0/8448`: the lease of the dead core expired once, another core redid its task, and all 8448 checked output words are correct.

### b) Tier 1 RTL: kill a core mid-job (about 1 minute)

```bash
python3 scripts/rtl/run_system.py --program sw/build/wordcount/program.mem \
    --data ref/data/wordcount/uniform --lease 15000 --kill 2:60000
```

This compiles the four-core chip with Icarus and kills core 2 at cycle 60 000. Expect:

```
RESULT status=PASS cycles=247831 ... expiries=1 ... halted2=0 ... kill2=60000 ...
CHECK golden_words=8448 mismatches=0
```

`halted2=0` shows that core 2 never finished. `expiries=1` shows that its lease ran out and its task was re-queued. `mismatches=0` shows that the output is exact anyway.

### c) Tier 2 RTL: kill a whole tile under the ring scheduler (about 3 minutes)

```bash
python3 scripts/t2/run_t2.py --program sw/build/sort/program.mem \
    --data ref/data/sort/skewed --lease 15000 --tilekill 1:60000
```

Tile 1 (core 1 *and* its scheduler unit) dies. The next unit on the ring takes over its tasks from a backup copy. Expect `RESULT status=PASS ...` and `CHECK golden_words=8196 mismatches=0`.

---

## 3. Running your own experiments

Both simulators (`scripts/rtl/run_system.py` for tier 1, `scripts/t2/run_t2.py` for tier 2) take the same options:

| Option | Meaning |
| --- | --- |
| `--program sw/build/{wordcount,sort}/program.mem` | which job to run |
| `--data ref/data/{wordcount,sort}/{uniform,skewed,edge}` | which input (with its expected output) |
| `--lease N` | lease length in cycles (the report uses 15000) |
| `--kill C:CYCLE` | crash core C at that cycle (repeatable) |
| `--slow C:D` | make core C a straggler that runs one cycle in D |
| `--ncores N` | use 1, 2 or 4 cores |
| `--lat L --intv I` | memory latency and cycles between memory requests (defaults 4 and 1) |
| `--maxcycles N` | give up after N cycles (default 5 000 000) |
| `--keep DIR` | keep the output memory dump |
| `--tilekill C:CYCLE` | *tier 2 only:* crash core C together with its queue unit |
| `--sched 0\|1` | *tier 2 only:* 0 = central scheduler, 1 = ring (default) |

A few things worth trying:

```bash
# A lease that is too short: livelock. Expect status=TIMEOUT, done_ok=0 and hundreds of expiries:
# every task keeps losing its lease and restarting. CHECK reports mismatches only because the
# job stopped before writing its reduce output; no wrong value is ever written.
python3 scripts/rtl/run_system.py --program sw/build/wordcount/program.mem \
    --data ref/data/wordcount/uniform --lease 3000 --maxcycles 800000

# A straggler at 1/4 speed: expect done_ok1=0 and done_stale1=4 -- its late completions are
# rejected, faster cores redo its tasks, and the output is still exact
python3 scripts/rtl/run_system.py --program sw/build/wordcount/program.mem \
    --data ref/data/wordcount/uniform --lease 15000 --slow 1:4

# Three of four cores die; one survivor finishes alone
python3 scripts/rtl/run_system.py --program sw/build/sort/program.mem \
    --data ref/data/sort/uniform --lease 15000 --kill 1:50000 --kill 2:90000 --kill 3:130000
```

**Reading the `RESULT` line.** `status` is PASS when the job ended. `end_cycle` is when the scheduler declared it done. `expiries` counts leases that ran out. `done_stale<c>` counts completions from core `c` that were rejected because the task had already moved on. `grants<c>`/`steals<c>` count tasks given to each core. `CHECK ... mismatches=0` means the output matched the golden model word for word.

---

## 4. Running the test suites

| What | Command | Time |
| --- | --- | --- |
| Tier 1 unit tests (memory system, scheduler) | `python3 scripts/rtl/run_tests.py --quick --no-validate` | minutes |
| Tier 1 scheduler vs. independent reference model | `python3 ver/run_vec.py` | minutes |
| Tier 2 unit tests (ring: directed + random) | `python3 scripts/t2/run_tests.py --quick --no-validate` | minutes |
| Tier 2 full-system runs (both jobs, both inputs, core and tile crashes) | `python3 scripts/t2/run_system_tests.py --jobs 4` | ~15 min |
| Tier 2 protocol model check (3 tiles, 1 tile crash, all fixes) | see below | ~15 s |
| Software: build checks, ISS matrix (150 runs), mutation test | `scripts/sw/check_sw.sh --quick` | needs Docker |
| Core: differential regression vs. the original Project 7 core | `scripts/core/run_all.sh` | needs Docker and the original sources |

Drop `--no-validate` if you have the course validator installed.

**Model check.** This explores every interleaving of a 3-tile ring with one tile crash and reports any property violation:

```bash
cd ver_t2
python3 run.py my_check N=3 phases="(3,)" crashes=1 steal_to="'lost'" \
    fixes="('F1','F2','F3','F4','F5','F6','F7','F8')"
```

Expect `states=464843 ...` and a `SUMMARY` with `'truncated': False` and `'viol': []`. The full report goes to `ver_t2/results/my_check.txt`. Leave out a fix, for example F7, to see the bug it repairs. `python3 matrix.py fixed` runs the whole set used in the report.

**Reproducing the report's measurements.** These take hours and write to `results/`:

```bash
python3 scripts/camp/runner.py pilot     # G, scaling, overhead, idle tails, pilots
python3 scripts/camp/runner.py full      # crash campaign, lease sweep, stragglers
python3 scripts/camp/analyze.py          # -> results/t1/summary.md
python3 scripts/t2/compare.py --jobs 4   # tier 1 vs tier 2 -> results/t2/compare.jsonl
python3 report/make_figures.py           # -> report/*.pdf (needs matplotlib)
```

The runner is resumable and skips runs that are already recorded. The recorded results are already in `results/t1/` and `results/t2/`.

---

## 5. Rebuilding the software (optional)

The two jobs are plain C (`sw/wordcount/`, `sw/sort/`) with a tiny runtime in `sw/common/`. The cross-compiler runs inside the course Docker image:

```bash
make -C sw all selftest        # -> sw/build/<job>/program.mem
python3 ref/gen_inputs.py      # regenerate inputs and golden outputs (seed 552)
```

The build fails on any instruction outside RV32I, any helper-library call, any mutable global variable, or an image over 32 KB. Those are the rules that keep the cores coherent without cache coherence.

---

## 6. What is where

| Folder | Contents |
| --- | --- |
| `rtl/core/` | copy of the Project 7 core with one added, default-off parameter that sends accesses with address bit 31 past the data cache |
| `rtl/mc/` | tier 1: memory system, port queues, arbiters, central scheduler (`mc_sched.v`), top level (`mc_top.v`) |
| `rtl/t2/` | tier 2: ring of queue units (`mc_ring.v`) and its top level |
| `tb/` | testbenches (`tb/mc/tb_mc.v` is the tier 1 system bench, `tb/t2/tb_t2.v` the tier 2 one) |
| `sw/` | the MapReduce jobs, runtime, linker script, Makefile, and prebuilt `build/` |
| `ref/` | input generator, golden models, and the 4-core instruction-set simulator (`iss.py`) |
| `ver/` | independent cycle-level reference model of the tier 1 scheduler and its test vectors |
| `ver_t2/` | explicit-state model checker for the tier 2 ring protocol |
| `scripts/` | runners for every test, campaign and comparison |
| `results/` | raw (`*.jsonl`) and summarised (`summary.md`) measurements |
| `docs/` | specifications (`SPEC.md`, `SPEC_T2.md`), decision record, journal, analysis notes, related-work audit |
| `report/` | the LaTeX report, bibliography and figures (see `report/README.md` to build it) |
| `rtl/ext/`, `scripts/ext/` | an *unfinished, unverified* extension for cores that compute wrong values; not used by anything above |

The memory map, scheduler registers and token format are specified in [`docs/SPEC.md`](docs/SPEC.md) (tier 1) and [`docs/SPEC_T2.md`](docs/SPEC_T2.md) (tier 2).

---

## Credits

The RV32I core is the ECE 552 Project 7 processor built by Ami Buch, Aditya Raj and Sunghwan Cho. The multicore, schedulers, software and verification were built on top of it, and the original core files are not modified. The project draws on MapReduce (Dean and Ghemawat), leases (Gray and Cheriton), failure detectors (Chandra and Toueg), fencing tokens (Burrows; Kleppmann) and Architect Labs' Frostbite. Full references are in the report.
