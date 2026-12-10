# WP-CORE directed test (d): an uncached store, then an uncached load of the
# same address, returns the new value. Also a loop of store/load pairs.
# RAM preset: word at byte address k = 0xD0000000 | k.
# Pass: a0 = 1. Fail: a0 = 0xdead, gp = failing check.
# EXPECT uc_reads=36 uc_writes=21
# EXPECT_MEM 0x5000 0x12345678
# EXPECT_MEM 0x5004 0x87654321
# EXPECT_MEM 0x5100 0x00000007
# EXPECT_MEM 0x5104 0x0000000A
# EXPECT_MEM 0x513C 0x00000034
# EXPECT_MEM 0x5200 0xCAFEF00D
.text
main:
  li s1, 0x80005000
  li t1, 0x12345678
  li t2, 0x87654321
  sw t1, 0(s1)           # uc write 1
  lw t3, 0(s1)           # uc read 1
  li gp, 1
  bne t3, t1, fail
  sw t2, 4(s1)           # uc write 2
  sw t2, 0(s1)           # uc write 3 (overwrite)
  sw t1, 0(s1)           # uc write 4 (overwrite back)
  lw t3, 4(s1)           # uc read 2
  li gp, 2
  bne t3, t2, fail
  lw t4, 0(s1)           # uc read 3 (back-to-back uc loads)
  li gp, 3
  bne t4, t1, fail

  # Loop: for i in 0..15: M[0x5100+4i] = 3i+7 (uncached), read back at once
  li s2, 0x80005100
  li a1, 0               # i
  li a2, 16
  li a3, 7               # value
  mv a4, s2
loop1:
  sw a3, 0(a4)           # uc writes 5..20
  lw a5, 0(a4)           # uc reads 4..19
  li gp, 4
  bne a5, a3, fail
  addi a3, a3, 3
  addi a4, a4, 4
  addi a1, a1, 1
  blt a1, a2, loop1

  # Sum all 16 words through uncached loads: sum(3i+7) = 3*120 + 112 = 472
  li a1, 0
  li a6, 0
  mv a4, s2
loop2:
  lw a5, 0(a4)           # uc reads 20..35
  add a6, a6, a5
  addi a4, a4, 4
  addi a1, a1, 1
  blt a1, a2, loop2
  li gp, 5
  li t6, 472
  bne a6, t6, fail

  # A cached load of a line written only through the alias sees the values
  li s3, 0x5100
  lw t0, 4(s3)
  li gp, 6
  li t6, 10
  bne t0, t6, fail

  # Store-load to an address whose cached alias line is cached and stale
  li s4, 0x5200
  li s5, 0x80005200
  lw t0, 0(s4)           # cache 0x5200 (preset)
  li t1, 0xCAFEF00D
  sw t1, 0(s5)           # uc write 21
  lw t2, 0(s5)           # uc read 36
  li gp, 7
  bne t2, t1, fail
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
