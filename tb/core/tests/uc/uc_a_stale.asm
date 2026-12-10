# WP-CORE directed test (a): an uncached load returns the CURRENT RAM word,
# even when the D-cache holds a stale copy of the line.
# RAM preset: word at byte address k = 0xD0000000 | k.
# Backdoor: a store to RAM 0x3FF00 with data T sets RAM[T] = 0xBD000000 | T[15:0].
# Pass: a0 = 1. Fail: a0 = 0xdead, gp = failing check.
# EXPECT uc_reads=4 uc_writes=3
# EXPECT_MEM 0x1000 0xBD001000
# EXPECT_MEM 0x1004 0x11111111
# EXPECT_MEM 0x1008 0xBD001008
.text
main:
  li s0, 0x1000          # cached address
  li s1, 0x80001000      # uncached alias of the same word
  li s2, 0x8003FF00      # backdoor trigger (uncached)

  # 1: cached load allocates line 0x1000
  lw t0, 0(s0)
  li gp, 1
  li t6, 0xD0001000
  bne t0, t6, fail

  # Backdoor: RAM[0x1000] = 0xBD001000. The cache is not told.
  sw s0, 0(s2)           # uc write 1

  # 2: a cached load hits the stale copy (documented behaviour)
  lw t1, 0(s0)
  li gp, 2
  bne t1, t6, fail

  # 3: an uncached load returns the current word
  lw t2, 0(s1)           # uc read 1
  li gp, 3
  li t6, 0xBD001000
  bne t2, t6, fail

  # 4: change RAM with an uncached store; cached copy stays old
  li t3, 0x11111111
  sw t3, 4(s1)           # uc write 2
  lw t4, 4(s0)
  li gp, 4
  li t6, 0xD0001004
  bne t4, t6, fail

  # 5: an uncached load returns the new word
  lw t5, 4(s1)           # uc read 2
  li gp, 5
  bne t5, t3, fail

  # 6: backdoor on a word of the cached line, then an uncached load at once
  addi t0, s0, 8
  sw t0, 0(s2)           # uc write 3 (backdoor RAM[0x1008] = 0xBD001008)
  lw t1, 8(s1)           # uc read 3
  li gp, 6
  li t6, 0xBD001008
  bne t1, t6, fail
  # 7: cached word of the same line is still the old value
  lw t2, 8(s0)
  li gp, 7
  li t6, 0xD0001008
  bne t2, t6, fail
  # 8: repeated uncached load still returns the current word
  lw t1, 8(s1)           # uc read 4
  li gp, 8
  li t6, 0xBD001008
  bne t1, t6, fail
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
