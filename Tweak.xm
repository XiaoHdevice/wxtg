#import <UIKit/UIKit.h>
#import "LEBoardHook.h"
#import "TGLocalEmojiInjector.h"
#import "TGStickerFetcher.h"

static NSTimer *gLEWatchdog = nil;

static void LEInstallBoardHook(void) {
    [LEBoardHook install];
    [TGLocalEmojiInjector install];

    // The panel is rebuilt on every open; if the host wipes the tab or the
    // controller, put it back instead of waiting for a respring.
    if (!gLEWatchdog) {
        gLEWatchdog = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                      repeats:YES
                                                        block:^(NSTimer *timer) {
            if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
            [LEBoardHook rescan];
        }];
        gLEWatchdog.tolerance = 0.75;
    }

    // Send a sticker to the bot from anywhere (Telegram, another phone, the
    // web client) and it lands in the panel without opening it first.
    // Long polling: one request parked ~25s, answered instantly on arrival.
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
        [TGStickerFetcher startInboxPolling];
    }
}

%ctor {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LEInstallBoardHook();
    });

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        LEInstallBoardHook();
    }];

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        [TGStickerFetcher startInboxPolling];
        LEInstallBoardHook();
    }];

    // iOS suspends the app anyway; a parked socket would just die and leave
    // the loop half-awake. Tear it down and restart cleanly on resume.
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        [TGStickerFetcher stopInboxPolling];
    }];

    [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        LEInstallBoardHook();
    }];
}
