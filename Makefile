TARGET := iphone:clang:16.5:14.0
ARCHS := arm64
INSTALL_TARGET_PROCESSES = WeChat Telegram

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = wxtg

# Paths to installed iOS arm64 dependencies (include/ and lib/).
FFMPEG_IOS ?= $(CURDIR)/deps/ffmpeg
RLOTTIE_IOS ?= $(CURDIR)/deps/rlottie
FFMPEG_INC = $(FFMPEG_IOS)/include
FFMPEG_LIBDIRS = -L$(FFMPEG_IOS)/lib

wxtg_FILES = Tweak.xm \
	TGStickerFetcher.m \
	TGStickerVideoConverter.m \
	TGStickerLottieConverter.mm \
	TGLocalEmojiInjector.m \
	LEPanelViewController.m \
	LESettingsSheet.m \
	LEToast.m \
	LELocalEmojiPageView.m \
	LELocalEmojiPanelCell.m \
	LEEmojiCell.m \
	LEBoardHook.m \
	LEFavoriteHelper.m \
	WXEmoticonSender.m

wxtg_CCFLAGS = -std=c++17
wxtg_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -I$(FFMPEG_INC) -I$(RLOTTIE_IOS)/include
wxtg_LDFLAGS = $(FFMPEG_LIBDIRS) -L$(RLOTTIE_IOS)/lib \
	-lavformat -lavcodec -lswscale -lavutil -lrlottie \
	-lz -lbz2 -liconv -lc++
wxtg_FRAMEWORKS = UIKit Foundation CoreGraphics ImageIO CoreMedia CoreVideo VideoToolbox AudioToolbox Security

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 WeChat Telegram || true"
