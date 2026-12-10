# crt0 -- runtime for one core of the 4-core MapReduce system (SPEC rule R9).
#
#   sp = 0x8000 + (CORE_ID + 1) * 0x2000      (top of this core's 8 KB scratch)
#   call main                                   (the worker loop)
#   ebreak                                      (halt when main returns)
#
# No .bss clear: R7 requires .bss to be empty. No .data copy: .data is empty too.
# CORE_ID is read with lw from 0xC000_0000 (uncached MMIO).

    .section .text.init, "ax"
    .globl _start
_start:
    lui     t0, 0xC0000             # t0 = 0xC000_0000 (MMIO base)
    lw      t1, 0(t0)               # t1 = CORE_ID
    addi    t1, t1, 1
    slli    t1, t1, 13              # (CORE_ID + 1) * 0x2000
    lui     sp, 0x8                 # 0x8000
    add     sp, sp, t1
    call    main
    ebreak                          # halt: main returned on END
1:  j       1b
