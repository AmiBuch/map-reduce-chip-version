# WP-CORE cached-only stress test for the differential regression.
# It exercises what the course tests do not: evictions (6 lines per set),
# NMRU order, write-miss allocation, back-to-back store bursts that fill the
# write FIFO (warm I-cache loops), and byte/half-word merges.
# No address has bit 31 set. Self-checking: a0 = 1 pass, 0xdead fail (gp).
.option norelax
.macro CHK g
  li t1, \g*0x200+8
  add t1, t1, t0
  lw t2, 0(t1)
  xor t3, t1, s1
  bne t2, t3, fail
.endm
.text
main:
  li s0, 0x1000
  li s1, 0x5A5A0000

  # Phase 1: groups 0..5 (6 lines per set), sets 0..7, 4 back-to-back stores
  li gp, 1
  li a1, 0
  li a2, 6
  li a4, 8
p1_i:
  slli t0, a1, 9
  add t0, t0, s0
  li a3, 0
p1_s:
  xor t1, t0, s1
  addi t2, t1, 4
  addi t3, t1, 8
  addi t4, t1, 12
  sw t1, 0(t0)
  sw t2, 4(t0)
  sw t3, 8(t0)
  sw t4, 12(t0)
  addi t0, t0, 16
  addi a3, a3, 1
  blt a3, a4, p1_s
  addi a1, a1, 1
  blt a1, a2, p1_i

  # Phase 2: read back, groups in reverse order, words out of order
  li gp, 2
  li a1, 5
p2_i:
  slli t0, a1, 9
  add t0, t0, s0
  li a3, 0
p2_s:
  lw t1, 0(t0)
  lw t2, 4(t0)
  lw t3, 12(t0)
  lw t4, 8(t0)
  xor t5, t0, s1
  bne t1, t5, fail
  addi t6, t5, 4
  bne t2, t6, fail
  addi t6, t5, 12
  bne t3, t6, fail
  addi t6, t5, 8
  bne t4, t6, fail
  addi t0, t0, 16
  addi a3, a3, 1
  blt a3, a4, p2_s
  addi a1, a1, -1
  bge a1, zero, p2_i

  # Phase 3: byte and half-word stores, then sub-word and word loads
  li gp, 3
  li a1, 0
  li a2, 3
  li s4, 0xFFFF00FF
  li s7, 0x0000FFFF
  li s2, -256
p3_i:
  slli t0, a1, 9
  add t0, t0, s0
  li a3, 0
p3_s:
  addi t1, a3, 0x80
  sb t1, 1(t0)
  sh t1, 6(t0)
  lb t2, 1(t0)
  lbu t3, 1(t0)
  lh t4, 6(t0)
  lw t5, 0(t0)
  lw t6, 4(t0)
  or s3, t1, s2
  bne t2, s3, fail
  bne t3, t1, fail
  bne t4, t1, fail
  xor s5, t0, s1
  and s5, s5, s4
  slli s6, t1, 8
  or s5, s5, s6
  bne t5, s5, fail
  xor s5, t0, s1
  addi s5, s5, 4
  and s5, s5, s7
  slli s6, t1, 16
  or s5, s5, s6
  bne t6, s5, fail
  addi t0, t0, 16
  addi a3, a3, 1
  blt a3, a4, p3_s
  addi a1, a1, 1
  blt a1, a2, p3_i

  # Phase 4: NMRU order per set: hits and misses in a fixed pattern
  li gp, 4
  mv t0, s0
  li a3, 0
p4_s:
  CHK 0
  CHK 1
  CHK 0
  CHK 2
  CHK 0
  CHK 1
  CHK 3
  CHK 1
  CHK 2
  CHK 4
  CHK 0
  CHK 5
  CHK 5
  CHK 1
  addi t0, t0, 16
  addi a3, a3, 1
  blt a3, a4, p4_s

  # Phase 5: store bursts that write-miss into the cache (groups 6, 7)
  li gp, 5
  li a1, 6
  li a2, 8
p5_i:
  slli t0, a1, 9
  add t0, t0, s0
  li a3, 0
p5_s:
  xor t1, t0, s1
  sw t1, 8(t0)
  sw t1, 0(t0)
  sb t1, 13(t0)
  sw t1, 4(t0)
  lw t2, 8(t0)
  bne t2, t1, fail
  addi t0, t0, 16
  addi a3, a3, 1
  blt a3, a4, p5_s
  addi a1, a1, 1
  blt a1, a2, p5_i
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
