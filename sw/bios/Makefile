# LiteX BIOS plus the "jtag" boot method (jtagboot.c).  hw/soc.py --board selects this directory as the
# "bios" software package; everything else is built from the LiteX sources.
include ../include/generated/variables.mak

# BIOS_DIRECTORY points here; hand the LiteX Makefile its own directory back (linker script, VPATH).
JTAG_BOOT_DIR := $(BIOS_DIRECTORY)
override BIOS_DIRECTORY := $(SOC_DIRECTORY)/software/bios
include $(BIOS_DIRECTORY)/Makefile

CFLAGS  += -I$(BIOS_DIRECTORY)
OBJECTS += jtagboot.o
VPATH   += $(JTAG_BOOT_DIR)
bios.elf: jtagboot.o
