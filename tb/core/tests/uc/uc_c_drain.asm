# WP-CORE directed test (c): cached stores before an uncached load are visible
# to it, because the write FIFO drains first. Order of cached and uncached
# stores to one word is kept.
# RAM preset: word at byte address k = 0xD0000000 | k.
# Pass: a0 = 1. Fail: a0 = 0xdead, gp = failing check.
# EXPECT uc_reads=14 uc_writes=2
# EXPECT_MEM 0x4000 0xAAAA0001
# EXPECT_MEM 0x4004 0xAAAA0002
# EXPECT_MEM 0x4008 0xAAAA0003
# EXPECT_MEM 0x400C 0xAAAA0002
# EXPECT_MEM 0x4010 0xBBBB0001
# EXPECT_MEM 0x4870 0xBBBB0001
# EXPECT_MEM 0x4874 0xD0004801
# EXPECT_MEM 0x4878 0x00014878
# EXPECT_MEM 0x4C00 0x00000011
# EXPECT_MEM 0x4C04 0x00000022
# EXPECT_MEM 0x4C08 0x00000033
# EXPECT_MEM 0x4C0C 0x00000044
# EXPECT_MEM 0x4C10 0x00000055
# EXPECT_MEM 0x4C14 0x00000066
.text
main:
  li s0, 0x4000
  li s1, 0x80004000
  lw t0, 0(s0)           # allocate line, so the next stores hit
  li t1, 0xAAAA0001
  li t2, 0xAAAA0002
  li t3, 0xAAAA0003
  sw t1, 0(s0)           # three back-to-back hit stores fill the FIFO
  sw t2, 4(s0)
  sw t3, 8(s0)
  lw t4, 8(s1)           # uc read 1: newest store
  li gp, 1
  bne t4, t3, fail
  lw t4, 0(s1)           # uc read 2
  li gp, 2
  bne t4, t1, fail
  lw t4, 4(s1)           # uc read 3
  li gp, 3
  bne t4, t2, fail

  # Write miss (allocate, then store), then an uncached load at once
  li s2, 0x4870          # set 7
  li s3, 0x80004870
  li t1, 0xBBBB0001
  sw t1, 0(s2)
  lw t4, 0(s3)           # uc read 4
  li gp, 4
  bne t4, t1, fail

  # Byte and half-word cached stores, then uncached word loads
  sb t1, 4(s2)           # RAM[0x4874] = 0xD0004801
  sh t1, 10(s2)          # RAM[0x4878] = 0x00014878
  lw t4, 4(s3)           # uc read 5
  li gp, 5
  li t6, 0xD0004801
  bne t4, t6, fail
  lw t4, 8(s3)           # uc read 6
  li gp, 6
  li t6, 0x00014878
  bne t4, t6, fail

  # Cached store then uncached store to one word: the uncached one is last
  sw t1, 12(s0)          # cached
  sw t2, 12(s1)          # uc write 1
  lw t4, 12(s1)          # uc read 7
  li gp, 7
  bne t4, t2, fail
  lw t4, 12(s0)          # 8: the cache keeps its own (older) value
  li gp, 8
  bne t4, t1, fail

  # Uncached store then cached write-miss store to one word: cached is last
  sw t2, 16(s1)          # uc write 2 (line 0x4010 not cached)
  sw t1, 16(s0)          # cached miss store
  lw t4, 16(s1)          # uc read 8
  li gp, 9
  bne t4, t1, fail

  # Six back-to-back cached miss/hit stores, then uncached loads
  li s4, 0x4C00
  li s5, 0x80004C00
  li a1, 0x11
  li a2, 0x22
  li a3, 0x33
  li a4, 0x44
  li a5, 0x55
  li a6, 0x66
  sw a1, 0(s4)           # miss (allocate)
  sw a2, 4(s4)
  sw a3, 8(s4)
  sw a4, 12(s4)
  sw a5, 16(s4)          # miss on the next line
  sw a6, 20(s4)
  lw t4, 0(s5)           # uc reads 9..14
  li gp, 10
  bne t4, a1, fail
  lw t4, 4(s5)
  li gp, 11
  bne t4, a2, fail
  lw t4, 8(s5)
  li gp, 12
  bne t4, a3, fail
  lw t4, 12(s5)
  li gp, 13
  bne t4, a4, fail
  lw t4, 16(s5)
  li gp, 14
  bne t4, a5, fail
  lw t4, 20(s5)
  li gp, 15
  bne t4, a6, fail
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
