export TARGET := iphone:clang:latest:15.0
export ARCHS = arm64 arm64e
export FINALPACKAGE = 1
export DEBUG = 0
export THEOS_PACKAGE_SCHEME = rootless
export GO_EASY_ON_ME = 1

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = EZCompleteUI


EZCompleteUI_FRAMEWORKS = UIKit Foundation AVFoundation CoreMIDI Speech QuickLook \
UniformTypeIdentifiers PDFKit QuickLookThumbnailing Security PhotosUI QuartzCore SafariServices ImageIO UserNotifications MediaPlayer AVKit Vision LinkPresentation

EZCompleteUI_CFLAGS = -fobjc-arc -Wno-deprecated -Wno-deprecated-declarations -Wno-error \
    -DHAVE_ARC4RANDOM_BUF -DHAVE_INTTYPES_H -DHAVE_PKCRYPT -DHAVE_STDINT_H -DHAVE_WZAES -DHAVE_ZLIB -DZLIB_COMPAT \
    -fmodules-cache-path=$(shell pwd)/.theos/module-cache
EZCompleteUI_LDFLAGS = -lz
EZCompleteUI_CODESIGN_FLAGS = -Sent.plist
EZCompleteUI_INFOPLIST_FILE = Resources/Info.plist
EZCompleteUI_RESOURCE_DIRS = Resources
EZCompleteUI_USER  = mobile
EZCompleteUI_GROUP = mobile
EZCompleteUI_INSTALL_PATH = /Applications

include $(THEOS_MAKE_PATH)/application.mk

# Keep the .deb lean: none of these reach the theos bundle in a usable
# form. The asset catalog is never compiled by theos, IMG_2264.png is
# referenced nowhere, and the AIFF/CAF originals are superseded by the AAC/MP3
# versions the code loads first. The repo keeps everything — the Xcode
# build is untouched.
after-stage::
	find "$(THEOS_STAGING_DIR)" -type d -name "Assets.xcassets" -exec rm -rf {} + 2>/dev/null || :
	find "$(THEOS_STAGING_DIR)" -name "IMG_2264.png" -delete 2>/dev/null || :
	find "$(THEOS_STAGING_DIR)" -name "*.aiff" -delete 2>/dev/null || :
	find "$(THEOS_STAGING_DIR)" -name "pb_slot_reels.caf" -delete 2>/dev/null || :
	find "$(THEOS_STAGING_DIR)" -name "crowded_casino.caf" -delete 2>/dev/null || :
