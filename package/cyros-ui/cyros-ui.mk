################################################################################
#
# cyros-ui
#
################################################################################

CYROS_UI_VERSION = 1.0
CYROS_UI_SITE = $(BR2_EXTERNAL_CYROS_PATH)/src/ui
CYROS_UI_SITE_METHOD = local
CYROS_UI_LICENSE = MIT
CYROS_UI_LICENSE_FILES = LICENSE

define CYROS_UI_BUILD_CMDS
	$(TARGET_MAKE_ENV) $(MAKE) -C $(@D) \
		CC="$(TARGET_CC)" CFLAGS="$(TARGET_CFLAGS) -Wall -Wextra" \
		LDFLAGS="$(TARGET_LDFLAGS)"
endef

define CYROS_UI_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/cyros-ui $(TARGET_DIR)/usr/bin/cyros-ui
	$(INSTALL) -D -m 0755 $(@D)/cyros-keyd $(TARGET_DIR)/usr/bin/cyros-keyd
endef

$(eval $(generic-package))
