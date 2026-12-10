#!/usr/bin/env python3
"""
check_image.py -- fail the build if a program breaks SPEC rules R7/R8 or the image limits.

Checks (all from objdump text, so the toolchain can stay in the container):
  1. Every instruction in the disassembly is RV32I as our core accepts it:
     the base integer instructions plus ebreak. FENCE, ECALL, CSR, M, A and
     any other mnemonic fail. ("unimp"/".word" also fail.)
  2. No call to a libgcc/libc helper (__mulsi3, __udivsi3, memset, memcpy, ...).
  3. .data, .sdata, .bss, .sbss are empty (R7), and no other allocated section
     than .text and .rodata has a non-zero size.
  4. The image (.text + .rodata) fits in 32 KB.

Usage: check_image.py <name> <disasm.txt> <sections.txt>
"""
import re
import sys

REAL = {
    "add", "sub", "sll", "slt", "sltu", "xor", "srl", "sra", "or", "and",
    "addi", "slti", "sltiu", "andi", "ori", "xori", "slli", "srli", "srai",
    "lui", "auipc",
    "beq", "bne", "blt", "bge", "bltu", "bgeu",
    "jal", "jalr",
    "lb", "lbu", "lh", "lhu", "lw", "sb", "sh", "sw",
    "ebreak",
}
PSEUDO = {
    "nop", "mv", "li", "la", "not", "neg", "seqz", "snez", "sltz", "sgtz",
    "beqz", "bnez", "blez", "bgez", "bltz", "bgtz",
    "bgt", "ble", "bgtu", "bleu",
    "j", "jr", "ret", "call", "tail",
    "zext.b",                       # andi rd, rs, 255
}
ALLOWED = REAL | PSEUDO


def encoding_ok(w: int) -> bool:
    """Exact RV32I encoding check, independent of objdump's mnemonic choice."""
    op, f3, f7 = w & 0x7F, (w >> 12) & 7, w >> 25
    if op in (0x37, 0x17, 0x6F):                    # lui auipc jal
        return True
    if op == 0x67:                                  # jalr
        return f3 == 0
    if op == 0x63:                                  # branches
        return f3 not in (2, 3)
    if op == 0x03:                                  # loads
        return f3 in (0, 1, 2, 4, 5)
    if op == 0x23:                                  # stores
        return f3 in (0, 1, 2)
    if op == 0x13:                                  # op-imm
        if f3 == 1:
            return f7 == 0
        if f3 == 5:
            return f7 in (0, 0x20)
        return True
    if op == 0x33:                                  # op
        return f7 == 0 or (f7 == 0x20 and f3 in (0, 5))
    return w == 0x00100073                          # ebreak only

HELPERS = re.compile(
    r"<(__(?:mul|div|udiv|mod|umod|ashl|ashr|lshr|cmp|ucmp|clz|ctz|popcount)\w*"
    r"|mem(?:set|cpy|move|cmp)|str\w+|abort)>")
DISASM = re.compile(r"^\s*[0-9a-f]+:\s+([0-9a-f]+)\s+([a-z.][a-z0-9._]*)")
IMAGE_MAX = 32 * 1024
EMPTY_SECTIONS = (".data", ".sdata", ".bss", ".sbss")
ALLOWED_ALLOC = (".text", ".rodata")


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__, file=sys.stderr)
        return 2
    name, dis_path, sec_path = sys.argv[1:4]
    errors = []

    text = open(dis_path).read()
    bad = []
    in_text = False
    for line in text.splitlines():
        if line.startswith("Disassembly of section"):
            in_text = ".text" in line
            continue
        m = DISASM.match(line)
        if m and in_text:
            word, mnem = m.group(1), m.group(2)
            if len(word) != 8:
                bad.append((line.strip(), "compressed/odd encoding"))
            elif not encoding_ok(int(word, 16)):
                bad.append((line.strip(), "encoding not RV32I/ebreak"))
            elif mnem not in ALLOWED:
                bad.append((line.strip(), mnem))
    if bad:
        errors.append("instructions outside RV32I(+ebreak) or illegal on our core:")
        for line, why in bad[:20]:
            errors.append("    %-60s <- %s" % (line, why))
    helpers = sorted(set(HELPERS.findall(text)))
    if helpers:
        errors.append("calls helper routines: " + ", ".join(helpers))

    # objdump -h: "Idx Name Size VMA LMA Off Algn" then a flags line
    lines = open(sec_path).read().splitlines()
    sections = {}
    for i, line in enumerate(lines):
        f = line.split()
        if len(f) >= 7 and f[0].isdigit():
            flags = lines[i + 1] if i + 1 < len(lines) else ""
            sections[f[1]] = (int(f[2], 16), int(f[3], 16), "ALLOC" in flags)
    for s in EMPTY_SECTIONS:
        if sections.get(s, (0, 0, False))[0]:
            errors.append("%s is %d bytes, must be 0 (rule R7)" % (s, sections[s][0]))
    for s, (size, vma, alloc) in sections.items():
        if alloc and size and s not in ALLOWED_ALLOC and s not in EMPTY_SECTIONS:
            errors.append("unexpected allocated section %s (%d bytes)" % (s, size))
    end = 0
    for s in ALLOWED_ALLOC:
        if s in sections:
            size, vma, _ = sections[s]
            end = max(end, vma + size)
    if sections.get(".text", (0, 1, 0))[1] != 0:
        errors.append(".text does not start at address 0")
    if end > IMAGE_MAX:
        errors.append("image ends at %d bytes, limit is %d" % (end, IMAGE_MAX))

    if errors:
        print("IMAGE CHECK FAILED: %s" % name, file=sys.stderr)
        for e in errors:
            print("  " + e, file=sys.stderr)
        return 1
    print("  ok  %-10s text %5d  rodata %4d  image end 0x%04x" % (
        name, sections.get(".text", (0,))[0], sections.get(".rodata", (0,))[0], end))
    return 0


if __name__ == "__main__":
    sys.exit(main())
