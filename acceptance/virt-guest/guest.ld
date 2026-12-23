ENTRY(_start)
SECTIONS {
  . = 0x40080000;
  .text : { KEEP(*(.text.boot)) *(.text .text.*) }
  .rodata : { *(.rodata .rodata.*) }
  . = ALIGN(4096); /* a write to a page of code would have it compiled again */
  .data : { *(.data .data.*) }
  .bss : { *(.bss .bss.* COMMON) }
}
