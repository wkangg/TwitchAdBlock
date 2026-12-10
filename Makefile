ifeq ($(SIDELOADED),1)
MODULES = jailed
endif

PACKAGE_VERSION = 0.5.0
ifdef APP_VERSION
  PACKAGE_VERSION := $(APP_VERSION)-$(PACKAGE_VERSION)
endif

TARGET := iphone:clang:latest:16.4
INSTALL_TARGET_PROCESSES = Twitch

ARCHS = arm64

# -dirty when the tweak's sources have uncommitted changes (or git status fails), so tools/check.py doesn't take
# the build for HEAD
GIT_COMMIT := $(shell git rev-parse --short=7 HEAD 2>/dev/null || echo unknown)$(shell s=$$(git status --porcelain -uall -- src include vendor Makefile 2>/dev/null) && test -z "$$s" || echo -dirty)
# Theos doesn't rebuild objects when only CFLAGS change, so the build marker (the commit tools/check.py reads) would stay
# whatever the file that holds it was last built with. Rebuild everything when the version or commit changes (not in
# a dry run, make -n, or make -q; the stamp is only written once the old objects are gone).
ifeq (,$(findstring n,$(firstword -$(MAKEFLAGS)))$(findstring q,$(firstword -$(MAKEFLAGS))))
STAMP_ERROR := $(shell mkdir -p .theos && if [ "$$(cat .theos/twab-version 2>/dev/null)" != '$(PACKAGE_VERSION) $(GIT_COMMIT)' ]; then rm -rf .theos/obj && printf '%s' '$(PACKAGE_VERSION) $(GIT_COMMIT)' > .theos/twab-version || echo failed; fi)
ifneq (,$(STAMP_ERROR))
$(error couldn't clear .theos/obj for version $(PACKAGE_VERSION))
endif
endif

ADDITIONAL_CFLAGS = -Wno-module-import-in-extern-c

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TwitchAdBlock

$(TWEAK_NAME)_FILES = $(filter-out src/Sideloaded.x, $(wildcard src/*.x src/*/*.x)) $(wildcard src/*.*m src/*/*.*m) vendor/fishhook/fishhook.c
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Iinclude -Isrc -Ivendor -DPACKAGE_VERSION=@\"$(PACKAGE_VERSION)\" -DGIT_COMMIT=@\"$(GIT_COMMIT)\"
$(TWEAK_NAME)_LOGOS_DEFAULT_GENERATOR = internal
ifeq ($(SIDELOADED),1)
  $(TWEAK_NAME)_FILES += src/Sideloaded.x
  CODESIGN_IPA = 0
  # The original bundle ID of the IPA being patched (tv.twitch or tv.twitch.beta)
  ifeq ($(TW_BUNDLE_ID),)
    TW_BUNDLE_ID = tv.twitch
  endif
  $(TWEAK_NAME)_CFLAGS += -DTW_BUNDLE_ID=@\"$(TW_BUNDLE_ID)\"
endif

include $(THEOS_MAKE_PATH)/tweak.mk
