/*
 * Program image for the 4-core MapReduce system.
 *
 *   0x0000  .text   (crt0 first)
 *   ....    .rodata
 *   max 32 KB (instruction RAM size; data-side image region 0x0000-0x7FFF)
 *
 * .data/.sdata/.bss/.sbss must be empty (rule R7). They are kept as output
 * sections here only so that the build check can see and reject them.
 * The stack is per-core scratch, set by crt0 (rule R9).
 */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{
    IMAGE (rx) : ORIGIN = 0x00000000, LENGTH = 32K
}

SECTIONS
{
    .text : {
        KEEP(*(.text.init))
        *(.text .text.*)
    } > IMAGE

    .rodata : ALIGN(4) {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } > IMAGE

    .data : ALIGN(4) {
        *(.data .data.*)
        *(.sdata .sdata.*)
    } > IMAGE

    .bss (NOLOAD) : ALIGN(4) {
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(COMMON)
    } > IMAGE

    /DISCARD/ : { *(.comment) *(.note.*) *(.riscv.attributes) *(.eh_frame*) }
}
