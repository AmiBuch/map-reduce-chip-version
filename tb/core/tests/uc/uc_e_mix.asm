# WP-CORE directed test (e): back-to-back mixes of uncached loads/stores and
# cached hits/misses, with load-use and forwarding dependencies.
# RAM preset: word at byte address k = 0xD0000000 | k.
# Pass: a0 = 1. Fail: a0 = 0xdead, gp = failing check.
# EXPECT uc_reads=25 uc_writes=15
# EXPECT_MEM 0x6000 0x00006100
# EXPECT_MEM 0x6004 0x00000005
# EXPECT_MEM 0x6008 0x0000000A
# EXPECT_MEM 0x600C 0xD0006100
# EXPECT_MEM 0x6010 0x80006020
# EXPECT_MEM 0x6020 0x00000006
# EXPECT_MEM 0x6300 0xD0006200
# EXPECT_MEM 0x631C 0xD0006223
# EXPECT_MEM 0x6400 0xA000C400
# EXPECT_MEM 0x641C 0xA000C446
.option norelax
.text
main:
  li s0, 0x6000
  li s1, 0x80006000
  li t0, 0x6100
  sw t0, 0(s1)           # w1: RAM[0x6000] = 0x6100
  li t0, 5
  sw t0, 4(s1)           # w2: RAM[0x6004] = 5
  lw a1, 0(s1)           # r1: 0x6100
  lw a2, 0(a1)           # load-use base; cached miss -> 0xD0006100
  lw a3, 4(s1)           # r2: 5
  add a4, a3, a3         # load-use (EX forward) -> 10
  addi a5, a3, 1         # MEM-EX forward -> 6
  sw a4, 8(s1)           # w3: store data forwarded from ALU
  lw a6, 8(s1)           # r3: 10
  lw a7, 0(a1)           # cached hit -> 0xD0006100
  sw a7, 12(s1)          # w4: store data from the load just before
  lw t1, 12(s1)          # r4: 0xD0006100
  xor t2, t1, a2         # load-use -> 0
  li gp, 1
  li t6, 0xD0006100
  bne a2, t6, fail
  li gp, 2
  li t6, 10
  bne a4, t6, fail
  li gp, 3
  li t6, 6
  bne a5, t6, fail
  li gp, 4
  bne a6, a4, fail
  li gp, 5
  bne t2, zero, fail

  # An uncached load result as the base of an uncached store and load
  li t0, 0x80006020
  sw t0, 16(s1)          # w5
  lw t3, 16(s1)          # r5: 0x80006020
  sw a5, 0(t3)           # w6: load-use base -> RAM[0x6020] = 6
  lw t4, 0(t3)           # r6
  li gp, 6
  bne t4, a5, fail

  # A cached miss, then an uncached load at once, then use both
  lw t5, 0x40(s0)        # cached miss -> 0xD0006040
  lw s2, 4(s1)           # r7: 5
  add s3, t5, s2         # -> 0xD0006045
  li gp, 7
  li t6, 0xD0006045
  bne s3, t6, fail

  # An uncached load, then a cached hit, then a branch on the uncached value
  lw s4, 8(s1)           # r8: 10
  lw s5, 0x44(s0)        # cached hit -> 0xD0006044
  li gp, 8
  bne s4, a4, fail
  li t6, 0xD0006044
  bne s5, t6, fail

  # An uncached load feeds jalr (load-use into the jump target)
  # (la needs a link step; build the address from the pc with jal instead)
  jal t0, here
here:
  addi t0, t0, 24        # = target - here (6 instructions; checked by objdump)
  sw t0, 24(s1)          # w7
  lw t1, 24(s1)          # r9
  jalr ra, 0(t1)
  li gp, 9
  j fail
target:

  # Loop i = 0..7:
  #   x = uc load M[i] (preset 0xD0006200 + 4i)
  #   cached store C[i] = x + i; y = cached load C[i]
  #   uc store M2[i] = y + y; acc += uc load M2[i]
  li s6, 0x80006200      # M
  li s7, 0x6300          # C (cached)
  li s8, 0x80006400      # M2
  li s9, 0               # i
  li s10, 8
  li s11, 0              # acc
loop:
  lw t0, 0(s6)           # r10..r17
  add t1, t0, s9         # load-use
  sw t1, 0(s7)           # cached store (miss on first word of a line)
  lw t2, 0(s7)           # cached hit (store-to-load through the cache)
  add t3, t2, t2         # load-use
  sw t3, 0(s8)           # w8..w15
  lw t4, 0(s8)           # r18..r25
  add s11, s11, t4       # load-use
  addi s6, s6, 4
  addi s7, s7, 4
  addi s8, s8, 4
  addi s9, s9, 1
  blt s9, s10, loop
  li gp, 10
  li t6, 0x00062118
  bne s11, t6, fail
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
