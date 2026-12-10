# Build the MapReduce jobs into program.mem (SPEC section 11).
#
#   make            build every job: build/<job>/program.mem (+ .elf .dis .sec .map)
#   make selftest   assemble the ISS self-test snippet: build/selftest/program.mem
#   make clean
#
# The cross-toolchain runs in the course container (GCC 15.1).
# The image check (tools/check_image.py) fails the build on any non-RV32I
# instruction, helper call, non-empty .data/.bss, or an image over 32 KB.

IMAGE   ?= coderkalyan/ece552-tools:latest
JOBS    := wordcount sort
CROSS   := riscv64-unknown-elf-
PYTHON  ?= python3
IMG_BYTES := 32768

CFLAGS  := -march=rv32i -mabi=ilp32 -O2 \
           -nostdlib -ffreestanding -fno-builtin \
           -msmall-data-limit=0 -fno-tree-loop-distribute-patterns \
           -fno-asynchronous-unwind-tables -fno-unwind-tables \
           -Wall -Wextra -Werror -Icommon
DOCKER  := docker run --rm -u $(shell id -u):$(shell id -g) -v "$(CURDIR)":/src -w /src $(IMAGE)
COMMON  := common/crt0.S common/worker.c common/mmio.h common/job.h common/link.ld

.PHONY: all clean selftest
all: $(foreach j,$(JOBS),build/$(j)/program.mem)

define JOB_RULE
build/$(1)/program.mem: $(1)/$(1).c $(COMMON) tools/check_image.py tools/bin2mem.py
	@mkdir -p build/$(1)
	$(DOCKER) bash -c 'set -e; \
	  $(CROSS)gcc $(CFLAGS) -T common/link.ld -Wl,-Map,build/$(1)/$(1).map \
	      common/crt0.S common/worker.c $(1)/$(1).c -o build/$(1)/$(1).elf; \
	  $(CROSS)objdump -d build/$(1)/$(1).elf > build/$(1)/$(1).dis; \
	  $(CROSS)objdump -h build/$(1)/$(1).elf > build/$(1)/$(1).sec; \
	  $(CROSS)objcopy -O binary -j .text -j .rodata build/$(1)/$(1).elf build/$(1)/$(1).bin'
	$(PYTHON) tools/check_image.py $(1) build/$(1)/$(1).dis build/$(1)/$(1).sec
	$(PYTHON) tools/bin2mem.py build/$(1)/$(1).bin $$@ $(IMG_BYTES)
endef
$(foreach j,$(JOBS),$(eval $(call JOB_RULE,$(j))))

# orchestrator: variant without heartbeats, for the RQ2 overhead measurement only.
# Output: build/<job>_nohb/program.mem. The default build is unchanged.
define NOHB_RULE
build/$(1)_nohb/program.mem: $(1)/$(1).c $(COMMON) tools/check_image.py tools/bin2mem.py
	@mkdir -p build/$(1)_nohb
	$(DOCKER) bash -c 'set -e; \
	  $(CROSS)gcc $(CFLAGS) -DNO_HEARTBEAT -T common/link.ld \
	      common/crt0.S common/worker.c $(1)/$(1).c -o build/$(1)_nohb/$(1).elf; \
	  $(CROSS)objdump -d build/$(1)_nohb/$(1).elf > build/$(1)_nohb/$(1).dis; \
	  $(CROSS)objdump -h build/$(1)_nohb/$(1).elf > build/$(1)_nohb/$(1).sec; \
	  $(CROSS)objcopy -O binary -j .text -j .rodata build/$(1)_nohb/$(1).elf build/$(1)_nohb/$(1).bin'
	$(PYTHON) tools/check_image.py $(1) build/$(1)_nohb/$(1).dis build/$(1)_nohb/$(1).sec
	$(PYTHON) tools/bin2mem.py build/$(1)_nohb/$(1).bin $$@ $(IMG_BYTES)
endef
$(foreach j,$(JOBS),$(eval $(call NOHB_RULE,$(j))))
.PHONY: nohb
nohb: $(foreach j,$(JOBS),build/$(j)_nohb/program.mem)

selftest: build/selftest/program.mem
build/selftest/program.mem: selftest/selftest.S
	@mkdir -p build/selftest
	$(DOCKER) bash -c 'set -e; \
	  $(CROSS)gcc -march=rv32i -mabi=ilp32 -nostdlib -Ttext=0 selftest/selftest.S -o build/selftest/selftest.elf; \
	  $(CROSS)objdump -d build/selftest/selftest.elf > build/selftest/selftest.dis; \
	  $(CROSS)objcopy -O binary -j .text build/selftest/selftest.elf build/selftest/selftest.bin'
	$(PYTHON) tools/bin2mem.py build/selftest/selftest.bin $@ $(IMG_BYTES)

clean:
	rm -rf build
