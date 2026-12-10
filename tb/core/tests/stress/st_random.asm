# WP-CORE cached-only random stress test for the differential regression.
# A 32-bit xorshift generator picks an address in a 4 KB region (4 lines per
# set: evictions) and an access kind: lw, sw, sb, sh, lbu, lh, lb, lhu.
# Loaded values go into a checksum in a0. There is no self-check: the
# regression compares the full trace with the original core.
# No address has bit 31 set.
.option norelax
.text
main:
  li s0, 0x2000          # region base
  li s1, 0x0FFC          # word-aligned 4 KB offset mask
  li s2, 0x12345678      # xorshift state
  li s3, 600             # iterations
  li a0, 0               # checksum
loop:
  # xorshift32: x ^= x << 13; x ^= x >> 17; x ^= x << 5
  slli t0, s2, 13
  xor s2, s2, t0
  srli t0, s2, 17
  xor s2, s2, t0
  slli t0, s2, 5
  xor s2, s2, t0
  and t1, s2, s1         # word offset
  add t1, t1, s0         # address
  srli t2, s2, 20
  andi t2, t2, 7         # access kind
  srli t3, s2, 24
  andi t3, t3, 3         # byte offset for sub-word accesses
  li t4, 0
  beq t2, t4, k_lw
  li t4, 1
  beq t2, t4, k_sw
  li t4, 2
  beq t2, t4, k_sb
  li t4, 3
  beq t2, t4, k_sh
  li t4, 4
  beq t2, t4, k_lbu
  li t4, 5
  beq t2, t4, k_lh
  li t4, 6
  beq t2, t4, k_lb
k_lhu:
  andi t3, t3, 2
  add t5, t1, t3
  lhu t6, 0(t5)
  add a0, a0, t6
  j next
k_lw:
  lw t6, 0(t1)
  add a0, a0, t6         # load-use
  j next
k_sw:
  sw s2, 0(t1)
  sw a0, 4(t1)           # second store back to back (word +4 stays in region+4)
  j next
k_sb:
  add t5, t1, t3
  sb s2, 0(t5)
  j next
k_sh:
  andi t3, t3, 2
  add t5, t1, t3
  sh a0, 0(t5)
  j next
k_lbu:
  add t5, t1, t3
  lbu t6, 0(t5)
  xor a0, a0, t6
  j next
k_lh:
  andi t3, t3, 2
  add t5, t1, t3
  lh t6, 0(t5)
  add a0, a0, t6
  j next
k_lb:
  add t5, t1, t3
  lb t6, 0(t5)
  sub a0, a0, t6
next:
  addi s3, s3, -1
  bne s3, zero, loop
  ebreak
