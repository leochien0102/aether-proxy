include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for aether-proxy
LUCI_DEPENDS:=+aether-proxy +luci-base +rpcd-mod-ucode
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-aether-proxy
PKG_VERSION:=1.3.6
PKG_RELEASE:=3

PKG_LICENSE:=GPL-3.0-or-later
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=leochien0102 <leochien0102@users.noreply.github.com>

# Release docs live beside this package in the source feed; changes invalidate prepare.
PKG_FILE_DEPENDS += $(CURDIR)/../docs/releases $(CURDIR)/tools/build-changelog.py \
	$(CURDIR)/tools/build-pages.py $(CURDIR)/tools/page-entry.js

# docs/10 T10.12: stamp both files from this package, not the backend version.
define Build/Prepare/luci-app-aether-proxy
	$(INSTALL_DIR) $(PKG_BUILD_DIR)/root/usr/share/aether-proxy-ui
	$(CP) $(PKG_BUILD_DIR)/root/usr/share/luci/menu.d/luci-app-aether-proxy.json \
		$(PKG_BUILD_DIR)/root/usr/share/aether-proxy-ui/menu.json
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/init.d/aether-proxy-ui
	python3 $(CURDIR)/tools/build-changelog.py $(CURDIR)/../docs/releases \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/aether-proxy/changelog.js
	sed -i 's|@@VERSION@@|$(PKG_VERSION)-r$(PKG_RELEASE)|g' \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/aether-proxy/common.js \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/aether-proxy/build.json
	python3 $(CURDIR)/tools/build-pages.py $(PKG_BUILD_DIR)/htdocs/luci-static/resources
endef

# docs/10: refresh plugin methods and LuCI caches without interrupting the running update transaction.
define Package/luci-app-aether-proxy/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/etc/init.d/aether-proxy-ui enable
/etc/init.d/aether-proxy-ui start || echo "luci-app-aether-proxy: menu sync failed" >&2
rm -f /tmp/luci-indexcache.*
rm -rf /tmp/luci-modulecache/
if [ -x /etc/init.d/rpcd ]; then
	/etc/init.d/rpcd reload || echo "luci-app-aether-proxy: rpcd reload failed (rc=$$?)" >&2
fi
exit 0
endef

define Package/luci-app-aether-proxy/conffiles
/etc/config/aetherproxy_ui
endef

define Package/luci-app-aether-proxy/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
if [ -x /etc/init.d/rpcd ]; then
	/etc/init.d/rpcd reload || echo "luci-app-aether-proxy: rpcd reload failed (rc=$$?)" >&2
fi
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
