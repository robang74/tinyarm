ENTRY(_start)
SECTIONS {
  . = 0xffffff8040080000; /* where the guest maps its image, which is loaded at 0x40080000 */
  .text : { KEEP(*(.text.boot)) *(.text .text.*) }
  .rodata : { *(.rodata .rodata.*) }
  . = ALIGN(4096); /* a write to a page of code would have it compiled again */
  .data : { *(.data .data.*) }
  .bss : { *(.bss .bss.* COMMON) }
}
