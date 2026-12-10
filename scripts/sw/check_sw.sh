#!/usr/bin/env bash
# check_sw.sh -- build both jobs, generate inputs, self-test the ISS, run the ISS matrix.
# Then runs the mutation test.
# Exits non-zero on any build-check failure, mismatch or rule violation.
#   scripts/sw/check_sw.sh            full matrix
#   scripts/sw/check_sw.sh --quick    fewer seeds
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
echo "== build (Docker GCC 15.1) =="
make -C sw all selftest
echo "== generate inputs and golden files =="
python3 ref/gen_inputs.py
echo "== ISS self-test =="
python3 ref/iss_selftest.py
echo "== ISS matrix =="
python3 scripts/sw/iss_matrix.py "$@"
echo "== mutation test (the checks must fail on broken code) =="
python3 scripts/sw/mutation_test.py
