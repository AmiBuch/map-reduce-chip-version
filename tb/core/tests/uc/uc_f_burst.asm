# WP-CORE directed test (f): bursts with a warm I-cache, so stores reach the
# D-cache back to back. This fills the write FIFO with uncached and cached
# stores, and makes uncached loads wait for the FIFO to drain.
# RAM preset: word at byte address k = 0xD0000000 | k.
# Pass: a0 = 1. Fail: a0 = 0xdead, gp = failing check.
# EXPECT uc_reads=24 uc_writes=24
# EXPECT_MEM 0x7000 0x00000103
# EXPECT_MEM 0x7004 0x00000203
# EXPECT_MEM 0x7008 0x00000303
# EXPECT_MEM 0x700C 0x00000203
# EXPECT_MEM 0x7010 0x00000403
# EXPECT_MEM 0x7014 0x00000403
# EXPECT_MEM 0x7040 0x00000103
# EXPECT_MEM 0x7044 0x00000203
# EXPECT_MEM 0x7048 0x00000303
# EXPECT_MEM 0x704C 0x00000403
# EXPECT_MEM 0x7050 0x00000103
# EXPECT_MEM 0x7054 0x00000303
.option norelax
.text
main:
  li s0, 0x7000
  li s1, 0x80007000
  li a1, 0               # iteration
  li a2, 4               # iterations
  li s11, 0              # accumulator
  lw t0, 0(s0)           # allocate line 0x7000
  lw t0, 16(s0)          # allocate line 0x7010
loop:
  addi t1, a1, 0x100
  addi t2, a1, 0x200
  addi t3, a1, 0x300
  addi t4, a1, 0x400
  # Four back-to-back uncached stores, then uncached loads at once
  sw t1, 0x40(s1)
  sw t2, 0x44(s1)
  sw t3, 0x48(s1)
  sw t4, 0x4C(s1)
  lw t5, 0x40(s1)
  lw t6, 0x4C(s1)
  li gp, 1
  bne t5, t1, fail
  li gp, 2
  bne t6, t4, fail
  # Four back-to-back cached hit stores, then uncached loads at once
  sw t1, 0(s0)
  sw t2, 4(s0)
  sw t3, 8(s0)
  sw t4, 16(s0)
  lw t5, 16(s1)
  lw t6, 0(s1)
  li gp, 3
  bne t5, t4, fail
  li gp, 4
  bne t6, t1, fail
  # Alternate uncached and cached stores, then loads of both kinds
  sw t1, 0x50(s1)
  sw t2, 12(s0)
  sw t3, 0x54(s1)
  sw t4, 20(s0)
  lw t5, 0x54(s1)
  lw t6, 12(s0)
  lw a3, 12(s1)
  li gp, 5
  bne t5, t3, fail
  li gp, 6
  bne t6, t2, fail
  li gp, 7
  bne a3, t2, fail
  add s11, s11, t5
  addi a1, a1, 1
  blt a1, a2, loop
  # sum of 0x300 + i for i = 0..3
  li gp, 8
  li t6, 0xC06
  bne s11, t6, fail
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
