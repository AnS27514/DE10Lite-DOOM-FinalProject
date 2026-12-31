# L2 firmware (rv32im, newlib, bare metal).  Included by sw/Makefile.  Run from WSL:  make -C sw fw -j2
# Needs riscv-none-elf-gcc in PATH.  DOOM engine objects are shared by all variants; only fw_main.o differs.
#   det_demo  deterministic clock, -timedemo demo1   (image.bin; L1 comparison, ISA simulator metrics)
#   rt_demo   timer0-based clock,  -timedemo demo1   (timing estimate with the cycle model)
#   det_title deterministic clock, no extra args     (title screen at frame 5)
#   rt_game   timer0-based clock,  no extra args     (normal game, for litex_sim / board; COPY mode, no flicker)
#   *_copy    same with DE10_VIDEO_MODE=COPY (I_VideoBuffer in SDRAM, copied to VRAM at vblank); other plain names = DIRECT
# Outputs: build/l2/<variant>.{elf,bin,map}; flash images build/l2/image.bin (= det_demo) and image_<variant>.bin.

# Firmware optimisation flags; override with FW_OPT=-O2 etc.
# make does not track flag changes: remove $(OBJROOT)/fw when changing FW_OPT.
FW_OPT   ?= -O2 -flto -funroll-loops
RVPREFIX ?= riscv-none-elf-
RVCC     := $(RVPREFIX)gcc
RVOBJCOPY:= $(RVPREFIX)objcopy
RVSIZE   := $(RVPREFIX)size
OUT_L2   := $(ROOT)/build/l2
FWDIR    := $(SW_DIR)fw
RVARCH   := -march=rv32im_zicsr -mabi=ilp32
RVDEFS   := -DCMAP256 -DDOOMGENERIC_RESX=320 -DDOOMGENERIC_RESY=200
CFLAGS_FWDG := $(RVARCH) $(FW_OPT) -w -fwrapv -fno-strict-aliasing -ffunction-sections -fdata-sections \
               -DNORMALUNIX -DLINUX -D_DEFAULT_SOURCE $(RVDEFS) -I$(DG)
CFLAGS_FWP  := $(RVARCH) $(FW_OPT) -Wall -Wextra -fwrapv -fno-strict-aliasing -ffunction-sections -fdata-sections \
               -D_DEFAULT_SOURCE $(RVDEFS) -I$(DG) -I$(SW_DIR)port -I$(SW_DIR)third_party -I$(SW_DIR)include
MEMDEFS  := $(shell sed -n 's/^\#define \(FW_BASE\|HEAP_BASE\|HEAP_END\) \(0x[0-9A-Fa-f]*\)UL.*/-Wl,--defsym=\1=\2/p' $(SW_DIR)include/memmap.h)
FWOBJ    := $(OBJROOT)/fw
# The firmware replaces upstream i_video.c by sw/port/i_video_de10.c (one object per DE10_VIDEO_MODE).
FW_DOOM_OBJ := $(addprefix $(FWOBJ)/doom/,$(addsuffix .o,$(filter-out i_video,$(DOOM_OBJS))))
FW_VARIANTS := det_demo rt_demo det_title rt_game det_demo_copy det_title_copy rt_game_copy
VMODE_det_demo := direct
VMODE_rt_demo := direct
VMODE_det_title := direct
VMODE_rt_game := copy
VMODE_det_demo_copy := copy
VMODE_det_title_copy := copy
VMODE_rt_game_copy := copy
FLAGS_det_demo  := -DDE10_DETERMINISTIC=1 '-DFW_ARGS=,"-timedemo","demo1"'
FLAGS_rt_demo   := '-DFW_ARGS=,"-timedemo","demo1"'
FLAGS_det_title := -DDE10_DETERMINISTIC=1
FLAGS_rt_game   :=
FLAGS_det_demo_copy  := $(FLAGS_det_demo)
FLAGS_det_title_copy := $(FLAGS_det_title)
FLAGS_rt_game_copy   := $(FLAGS_rt_game)
WAD      ?= $(ROOT)/wad/doom1.wad

.PHONY: fw
fw: $(foreach v,$(FW_VARIANTS),$(OUT_L2)/$(v).bin) $(OUT_L2)/image.bin $(OUT_L2)/image_rt_demo.bin \
    $(OUT_L2)/image_det_title.bin $(OUT_L2)/image_rt_game.bin $(OUT_L2)/image_det_demo_copy.bin     $(OUT_L2)/image_det_title_copy.bin $(OUT_L2)/image_rt_game_copy.bin

$(FWOBJ)/doom/%.o: $(DG)/%.c $(wildcard $(DG)/*.h)
	@mkdir -p $(dir $@)
	$(RVCC) $(CFLAGS_FWDG) -c $< -o $@
# --wrap=I_Error must see I_Error as an external symbol: keep its definition out of LTO (no-op without -flto).
$(FWOBJ)/doom/i_system.o: CFLAGS_FWDG += -fno-lto
$(FWOBJ)/crt0.o: $(FWDIR)/crt0.S
	@mkdir -p $(dir $@)
	$(RVCC) $(RVARCH) -c $< -o $@
$(FWOBJ)/syscalls.o: $(FWDIR)/syscalls.c $(FWDIR)/de10_fw.h $(SW_DIR)include/memmap.h
	@mkdir -p $(dir $@)
	$(RVCC) $(CFLAGS_FWP) -I$(FWDIR) -c $< -o $@
$(FWOBJ)/de10_video.o: $(SW_DIR)port/de10_video.c $(wildcard $(SW_DIR)port/*.h)
	@mkdir -p $(dir $@)
	$(RVCC) $(CFLAGS_FWP) -c $< -o $@
$(FWOBJ)/de10_input.o: $(SW_DIR)port/de10_input.c $(wildcard $(SW_DIR)port/*.h) $(SW_DIR)include/memmap.h
	@mkdir -p $(dir $@)
	$(RVCC) $(CFLAGS_FWP) -c $< -o $@
# i_video_de10.c includes the DOOM headers (CFLAGS_FWDG style: warnings off for third-party headers).
$(FWOBJ)/i_video_direct.o: $(SW_DIR)port/i_video_de10.c $(wildcard $(SW_DIR)port/*.h) $(FWDIR)/de10_fw.h $(SW_DIR)include/memmap.h
	@mkdir -p $(dir $@)
	$(RVCC) $(CFLAGS_FWDG) -I$(SW_DIR)port -I$(SW_DIR)include -DDE10_VIDEO_MODE=1 -c $< -o $@
$(FWOBJ)/i_video_copy.o: $(SW_DIR)port/i_video_de10.c $(wildcard $(SW_DIR)port/*.h) $(FWDIR)/de10_fw.h $(SW_DIR)include/memmap.h
	@mkdir -p $(dir $@)
	$(RVCC) $(CFLAGS_FWDG) -I$(SW_DIR)port -I$(SW_DIR)include -DDE10_VIDEO_MODE=2 -c $< -o $@

define FW_RULES
$(FWOBJ)/fw_main_$(1).o: $(SW_DIR)port/fw_main.c $(wildcard $(SW_DIR)port/*.h) $(FWDIR)/de10_fw.h $(SW_DIR)include/memmap.h
	@mkdir -p $$(dir $$@)
	$(RVCC) $(CFLAGS_FWP) $(FLAGS_$(1)) -c $$< -o $$@
$(OUT_L2)/$(1).elf: $(FW_DOOM_OBJ) $(FWOBJ)/crt0.o $(FWOBJ)/syscalls.o $(FWOBJ)/de10_video.o $(FWOBJ)/de10_input.o $(FWOBJ)/i_video_$(VMODE_$(1)).o $(FWOBJ)/fw_main_$(1).o $(FWDIR)/linker.ld $(SW_DIR)include/memmap.h
	@mkdir -p $(OUT_L2)
	$(RVCC) $(RVARCH) $(FW_OPT) -nostartfiles --specs=nosys.specs -T $(FWDIR)/linker.ld $(MEMDEFS) \
	  -Wl,--gc-sections -Wl,--wrap=I_Error -Wl,-Map=$(OUT_L2)/$(1).map \
	  $(FWOBJ)/crt0.o $(FW_DOOM_OBJ) $(FWOBJ)/syscalls.o $(FWOBJ)/de10_video.o $(FWOBJ)/de10_input.o $(FWOBJ)/i_video_$(VMODE_$(1)).o $(FWOBJ)/fw_main_$(1).o -lm -o $$@
	$(RVSIZE) $$@
$(OUT_L2)/$(1).bin: $(OUT_L2)/$(1).elf
	$(RVOBJCOPY) -O binary $$< $$@
endef
$(foreach v,$(FW_VARIANTS),$(eval $(call FW_RULES,$(v))))

MKIMAGE = python3 $(ROOT)/tools/mkimage.py --memmap $(ROOT)/config/memmap.json --wad $(WAD)
$(OUT_L2)/image.bin: $(OUT_L2)/det_demo.bin $(WAD) $(ROOT)/tools/mkimage.py $(ROOT)/config/memmap.json
	$(MKIMAGE) --fw $< -o $@
$(OUT_L2)/image_%.bin: $(OUT_L2)/%.bin $(WAD) $(ROOT)/tools/mkimage.py $(ROOT)/config/memmap.json
	$(MKIMAGE) --fw $< -o $@
