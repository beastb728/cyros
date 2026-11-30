include $(sort $(wildcard $(BR2_EXTERNAL_CYROS_PATH)/package/*/*.mk))

# GRUB 2.14 links its i386-pc core with --image-base when the linker
# accepts it. With binutils 2.45 that puts the ELF headers in front of the
# code (start 0x9074 instead of 0x9000) and grub-mkimage rejects the
# result, so make configure fall back to the classic -Ttext link.
GRUB2_CONF_ENV += ax_cv_check_ldflags___Wl___image_base_0x400000=no
