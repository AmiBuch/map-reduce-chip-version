# selftest.S -- hand-written RV32I snippet with known results for the ISS self-test.
# Expected register values are in ref/iss_selftest.py (computed by hand, not by the ISS).
    .text
    .globl _start
_start:
    li    x1, -5                 # 0xFFFFFFFB
    li    x2, 3
    slt   x3, x1, x2             # signed  -5 < 3          -> 1
    sltu  x4, x1, x2             # unsigned 0xFFFFFFFB < 3  -> 0
    slti  x5, x1, -4             # -5 < -4                 -> 1
    sltiu x6, x2, -1             # 3 < 0xFFFFFFFF          -> 1
    sra   x7, x1, x2             # -5 >> 3 (arith)         -> 0xFFFFFFFF
    srl   x8, x1, x2             # 0xFFFFFFFB >> 3         -> 0x1FFFFFFF
    sll   x9, x2, x1             # shamt = 27: 3 << 27     -> 0x18000000
    srai  x10, x1, 1             # -5 >> 1                 -> 0xFFFFFFFD
    lui   x11, 0x8               # 0x8000 (core 0 scratch)
    li    x12, 0x80FF7F01
    sw    x12, 0(x11)
    lb    x13, 0(x11)            # 0x01                    -> 1
    lb    x14, 1(x11)            # 0x7F                    -> 0x7F
    lb    x15, 2(x11)            # 0xFF                    -> 0xFFFFFFFF
    lbu   x16, 2(x11)            # 0xFF                    -> 0xFF
    lh    x17, 2(x11)            # 0x80FF                  -> 0xFFFF80FF
    lhu   x18, 2(x11)            # 0x80FF                  -> 0x000080FF
    sh    x2, 2(x11)             # word -> 0x00037F01
    lw    x19, 0(x11)            #                         -> 0x00037F01
    sb    x1, 3(x11)             # word -> 0xFB037F01
    lw    x20, 0(x11)            #                         -> 0xFB037F01
    lui   x21, %hi(target)
    addi  x21, x21, %lo(target)
    addi  x21, x21, 1            # odd address: jalr must clear bit 0
    jalr  x22, 0(x21)
retpt:
    li    x23, 0xBAD             # skipped
target:
    lui   x30, %hi(retpt)
    addi  x30, x30, %lo(retpt)
    sub   x22, x22, x30          # link - retpt            -> 0
    li    x25, 0
    blt   x1, x2, 1f             # -5 < 3 signed: taken
    addi  x25, x25, 1
1:  bltu  x1, x2, 2f             # unsigned: not taken
    addi  x25, x25, 2
2:  bge   x2, x1, 3f             # 3 >= -5: taken
    addi  x25, x25, 4
3:  bgeu  x1, x2, 4f             # unsigned: taken
    addi  x25, x25, 8
4:                               # x25 -> 2
    sub   x26, x2, x1            # 3 - (-5)                -> 8
    xori  x27, x1, -1            # ~(-5)                   -> 4
    li    x28, 0x7FFFFFFF
    addi  x28, x28, 1            # wrap                    -> 0x80000000
here:
    auipc x29, 0
    lui   x30, %hi(here)
    addi  x30, x30, %lo(here)
    sub   x29, x29, x30          # auipc - here            -> 0
    addi  x0, x0, 5              # write to x0 is dropped
    mv    x31, x0                #                         -> 0
    andi  x24, x1, 0x0F0         # 0xFFFFFFFB & 0xF0       -> 0xF0
    srli  x30, x1, 28            #                         -> 0xF
    jal   x0, end                # forward jal, rd = x0
    li    x31, 0xBAD             # skipped
end:
    ebreak
