#!/usr/bin/env bash
# WP-CORE: assemble every .asm file in a directory to <name>.mem, following
# the course Makefile (as, objcopy --pad-to=PAD, xxd byte-per-token format).
# Usage: build_tests.sh <dir> [pad]   (pad defaults to 0x400, as the Makefile)
set -euo pipefail
DIR=$(cd "$1" && pwd)
PAD=${2:-0x400}
IMG=coderkalyan/ece552-tools:latest
docker run --rm -u "$(id -u):$(id -g)" -v "$DIR":/src -w /src "$IMG" bash -c "
set -e
for f in *.asm; do
  n=\${f%.asm}
  riscv64-unknown-elf-as -march=rv32i -mabi=ilp32 \$f -o \$n.o
  riscv64-unknown-elf-objcopy -O binary -j .text --pad-to=$PAD \$n.o \$n.hex
done"
for h in "$DIR"/*.hex; do
  xxd -g 1 -c 4 -p "$h" | sed 's/../& /g' > "${h%.hex}.mem"
done
ls "$DIR"/*.mem | wc -l
