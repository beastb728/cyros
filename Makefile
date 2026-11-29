# CyrOS top-level build.
#
#   make            configure (first time) and build the image
#   make run        boot the image in QEMU on this terminal
#   make test       run the shell test suite on the host
#   make lint       shellcheck every CyrOS script
#   make menuconfig / linux-menuconfig / clean / distclean

BUILDROOT     := buildroot
BUILDROOT_REF := aed60cba39aa2e3e189f8520412c807bf7fcb768
DEFCONFIG     := $(CURDIR)/board/cyros/configs/cyros_defconfig
BR_MAKE       := $(MAKE) -C $(BUILDROOT)
SCRIPTS       := $(wildcard board/cyros/overlay/usr/bin/*) \
                 board/cyros/overlay/usr/lib/cyros/common.sh \
                 board/cyros/overlay/etc/init.d/S99cyros \
                 board/cyros/overlay/etc/profile.d/cyros.sh \
                 board/cyros/post-image.sh tests/run.sh

.PHONY: all build config menuconfig linux-menuconfig savedefconfig run test lint clean distclean

all: build

$(BUILDROOT)/Makefile:
	git submodule update --init $(BUILDROOT) 2>/dev/null || \
	  git clone https://gitlab.com/buildroot.org/buildroot.git $(BUILDROOT)
	git -C $(BUILDROOT) checkout -q $(BUILDROOT_REF)

$(BUILDROOT)/.config: $(DEFCONFIG) | $(BUILDROOT)/Makefile
	$(BR_MAKE) defconfig BR2_DEFCONFIG=$(DEFCONFIG)

config: $(BUILDROOT)/.config

build: $(BUILDROOT)/.config
	$(BR_MAKE)

menuconfig linux-menuconfig: $(BUILDROOT)/.config
	$(BR_MAKE) $@

savedefconfig: $(BUILDROOT)/.config
	$(BR_MAKE) savedefconfig BR2_DEFCONFIG=$(DEFCONFIG)

run:
	$(BUILDROOT)/output/images/start-qemu.sh --serial-only

test:
	sh tests/run.sh

lint:
	shellcheck -s sh -e SC1090,SC1091,SC2086 $(SCRIPTS)

clean:
	$(BR_MAKE) clean

distclean:
	$(BR_MAKE) distclean
