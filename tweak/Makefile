TARGET := iphone:clang:latest:15.0
ARCHS := arm64 arm64e
THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = com.apple.WebKit.Networking

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Downlevel
Downlevel_FILES = Tweak.x dlhtml.c
Downlevel_FRAMEWORKS = JavaScriptCore
Downlevel_CFLAGS = -fobjc-arc
# Plain ObjC runtime swizzling; no Substrate/ElleKit hooking API needed.
Downlevel_LOGOS_DEFAULT_GENERATOR = internal

include $(THEOS_MAKE_PATH)/tweak.mk

# Embed shim.js into the binary (shim_js[], shim_js_len).
before-all::
	@perl -e 'local $$/; my $$d = <>; print "unsigned char shim_js[] = {", join(",", map { sprintf "0x%02x", $$_ } unpack("C*", $$d)), "};\nunsigned int shim_js_len = ", length($$d), ";\n"' shim.js > shim.inc

