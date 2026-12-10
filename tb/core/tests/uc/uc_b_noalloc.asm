# WP-CORE directed test (b): uncached stores and loads do not allocate and do
# not change a cached line or the NMRU state.
# RAM preset: word at byte address k = 0xD0000000 | k.
# Backdoor: a store to RAM 0x3FF00 with data T sets RAM[T] = 0xBD000000 | T[15:0].
# Pass: a0 = 1. Fail: a0 = 0xdead, gp = failing check.
# EXPECT uc_reads=3 uc_writes=6
# EXPECT_MEM 0x2000 0x22220000
# EXPECT_MEM 0x2450 0x44440000
# EXPECT_MEM 0x2860 0xBD002860
# EXPECT_MEM 0x3100 0x55550000
# EXPECT_MEM 0x3300 0x55550000
.text
main:
  li s2, 0x8003FF00      # backdoor trigger (uncached)

  # --- A cached line keeps its old value after an uncached store ---
  li s0, 0x2000
  li s1, 0x80002000
  lw t0, 0(s0)           # allocate line 0x2000
  li t3, 0x22220000
  sw t3, 0(s1)           # uc write 1: RAM only
  lw t1, 0(s0)           # 1: cached hit returns the OLD value
  li gp, 1
  li t6, 0xD0002000
  bne t1, t6, fail

  # --- An uncached store to a line that is not cached does not allocate ---
  li s3, 0x2450          # set 5, never accessed before
  li s4, 0x80002450
  li t3, 0x33330000
  sw t3, 0(s4)           # uc write 2
  lw t1, 0(s3)           # 2: cached miss fetches the NEW value
  li gp, 2
  bne t1, t3, fail
  li t4, 0x44440000
  sw t4, 0(s4)           # uc write 3: now the cached copy is stale
  lw t1, 0(s3)           # 3: cached hit returns 0x33330000
  li gp, 3
  bne t1, t3, fail
  lw t2, 0(s4)           # uc read 1; 4: returns 0x44440000
  li gp, 4
  bne t2, t4, fail

  # --- An uncached load does not allocate ---
  li s5, 0x2860          # set 6, never accessed before
  li s6, 0x80002860
  lw t0, 0(s6)           # uc read 2; 5: returns preset value
  li gp, 5
  li t6, 0xD0002860
  bne t0, t6, fail
  sw s5, 0(s2)           # uc write 4: backdoor RAM[0x2860] = 0xBD002860
  lw t1, 0(s5)           # 6: cached load must MISS and fetch the new value
  li gp, 6
  li t6, 0xBD002860
  bne t1, t6, fail

  # --- Uncached accesses do not change NMRU state ---
  # P, Q, R all map to set 16.
  li s7, 0x3100          # P
  li s8, 0x3300          # Q
  li s9, 0x3500          # R
  li s10, 0x80003100     # P alias
  li s11, 0x80003300     # Q alias
  lw t0, 0(s7)           # P -> way 0
  lw t0, 0(s8)           # Q -> way 1
  lw t0, 0(s7)           # P hit: victim is now Q's way
  li t3, 0x55550000
  sw t3, 0(s10)          # uc write 5: P is now stale in the cache
  lw t1, 0(s11)          # uc read 3: Q alias; 7: preset value
  li gp, 7
  li t6, 0xD0003300
  bne t1, t6, fail
  sw t3, 0(s11)          # uc write 6: RAM Q = 0x55550000
  lw t2, 0(s9)           # R miss: must evict Q (the NMRU victim), not P
  li gp, 8
  li t6, 0xD0003500
  bne t2, t6, fail
  lw t0, 0(s7)           # 9: P still cached -> OLD value
  li gp, 9
  li t6, 0xD0003100
  bne t0, t6, fail
  lw t0, 0(s8)           # 10: Q was evicted -> fetches 0x55550000
  li gp, 10
  bne t0, t3, fail
  j pass

pass:
  li a0, 1
  ebreak
fail:
  li a0, 0xdead
  ebreak
