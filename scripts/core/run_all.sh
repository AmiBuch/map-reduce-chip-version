#!/usr/bin/env bash
# WP-CORE: full check from a clean state.
#  1. delete and re-assemble every test program (Docker toolchain)
#  2. course validator on rtl/core/*.v
#  3. differential regression (orig vs UNCACHED_EN=0 vs UNCACHED_EN=1)
#  4. directed uncached tests (UNCACHED_EN=1, 6 timings)
#  5. negative control (directed tests with UNCACHED_EN=0 must fail)
#  6. mutation self-check (one-line bugs in a scratch copy must be caught)
# Logs go to $LOG_DIR (default: a new temp directory). Exit 0 only if all pass.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
LOG_DIR=${LOG_DIR:-$(mktemp -d -t wpcore_logs_XXXX)}
mkdir -p "$LOG_DIR"
status=0
step() { echo "== $1"; }

step "clean and assemble"
for d in tb/core/tests/course tb/core/tests/uc tb/core/tests/stress; do
  rm -f $d/*.o $d/*.hex $d/*.mem
done
scripts/core/build_tests.sh tb/core/tests/course 0x400 || status=1
scripts/core/build_tests.sh tb/core/tests/uc 0x1000 || status=1
scripts/core/build_tests.sh tb/core/tests/stress 0x1000 || status=1

step "validator"
if ~/.local/bin/ece552 validate -w rtl/core/*.v > "$LOG_DIR/validate.log" 2>&1; then
  echo "validator: PASS (exit 0)"
else
  echo "validator: FAIL"; cat "$LOG_DIR/validate.log"; status=1
fi

step "differential regression"
python3 scripts/core/regress.py > "$LOG_DIR/regress.log" 2>&1 || status=1
tail -n 2 "$LOG_DIR/regress.log"

step "directed uncached tests"
python3 scripts/core/uc_tests.py > "$LOG_DIR/uc_tests.log" 2>&1 || status=1
tail -n 2 "$LOG_DIR/uc_tests.log"

step "negative control (UNCACHED_EN=0)"
python3 scripts/core/uc_tests.py --uncached-en 0 --expect-fail --timings 4/2,8/4 \
  > "$LOG_DIR/uc_negative.log" 2>&1 || status=1
tail -n 2 "$LOG_DIR/uc_negative.log"

step "mutation self-check"
python3 scripts/core/mutate.py > "$LOG_DIR/mutate.log" 2>&1 || status=1
grep -E "^M|->|RESULT" "$LOG_DIR/mutate.log"

echo "logs: $LOG_DIR"
if [ $status -eq 0 ]; then echo "ALL: PASS"; else echo "ALL: FAIL"; fi
exit $status
