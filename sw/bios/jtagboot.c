/* Boot method "jtag": wait for hw/jtag_loader.py's host side (tools/l5_load.ps1) to fill SDRAM, then jump.
 * Runs after sdram_init() and its memtest, which would otherwise overwrite the loaded images.
 * The two flag words are BOOT_READY / BOOT_GO in hw/jtag_loader.py. */
#include <stdio.h>

#include <generated/csr.h>
#include <generated/mem.h>

#include "boot.h"

#define BOOT_READY 0xB0070001u
#define BOOT_GO    0xB00700A0u

/* Lowest priority number runs first: ahead of serial boot (0). */
#define JTAG_BOOT_PRIORITY (-10)

static int jtag_boot_method(void)
{
	ctrl_scratch_write(BOOT_READY);
	printf("Waiting for JTAG load...\n");
	while (ctrl_scratch_read() != BOOT_GO)
		;
	boot(0, 0, 0, MAIN_RAM_BASE);
}

define_boot_method(jtag, jtag_boot_method, JTAG_BOOT_PRIORITY);
