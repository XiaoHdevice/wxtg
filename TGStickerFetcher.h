//
//  TGStickerFetcher.h
//  Standalone Telegram sticker-pack reader / downloader.
//  Extracted from ZDY_v1.3.8.dylib (LocalEmojiPageView -> sub_A8624).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^TGStickerProgress)(NSInteger completed, NSInteger total, NSString *message);
typedef void (^TGStickerCompletion)(NSDictionary * _Nullable setInfo,
                                    NSArray<NSString *> * _Nullable savedPaths,
                                    NSError * _Nullable error);

/// Full: download every sticker and convert webm/tgs/webp to animated GIF.
/// Fast: download Telegram's static thumbnail only, so a 50-sticker pack
///       imports in a couple of seconds instead of a minute.
typedef NS_ENUM(NSInteger, TGStickerImportMode) {
    TGStickerImportModeFull = 0,
    TGStickerImportModeFast = 1,
};

FOUNDATION_EXPORT NSString * const TGStickerErrorDomain;

@interface TGStickerFetcher : NSObject

/// NSUserDefaults key: com.custom.localemoji.telegramBotToken
/// Returns an empty string until the user binds a bot.
+ (NSString *)defaultBotToken;
+ (void)setDefaultBotToken:(NSString *)token;
+ (BOOL)hasCustomBotToken;

/// Defaults to the official Telegram Bot API. An optional proxy must use HTTPS.
+ (NSString *)apiBase;
+ (void)setApiBase:(NSString *)base;

/// Current Bot API endpoint; a configured proxy is never tried implicitly.
+ (NSArray<NSString *> *)baseCandidates;
/// Probes the configured endpoint with getMe.
/// Completion runs on the main queue with the winning base (nil = none work).
+ (void)probeConnectivityWithCompletion:(nullable void (^)(NSString * _Nullable base, NSError * _Nullable error))completion;
/// Forget the probed base so the next request re-tests.
+ (void)resetResolvedBase;

/// Verify a proxy with getMe. Completion runs on the main queue.
+ (void)checkProxy:(NSString *)base
             token:(NSString *)token
        completion:(nullable void (^)(NSString * _Nullable username, NSError * _Nullable error))completion;

/// Import speed. Fast (default) imports WebP stickers as real GIFs and uses
/// Telegram's static preview for WebM/TGS stickers, so a big pack lands in
/// seconds. Full converts everything to animated GIF.
+ (TGStickerImportMode)importMode;
+ (void)setImportMode:(TGStickerImportMode)mode;

/// Validates a token with getMe. Completion runs on the main queue.
+ (void)validateToken:(NSString *)token
           completion:(void (^ _Nullable)(NSString * _Nullable username, NSError * _Nullable error))completion;

/// Accepts "https://t.me/addstickers/NAME", "t.me/addstickers/NAME?x=1",
/// "addstickers/NAME", "NAME", or a raw set name.
+ (nullable NSString *)normalizePackName:(NSString *)input;

/// Fetches sticker-set metadata only. Completion runs on the main queue.
+ (void)fetchPackInfo:(NSString *)input
                token:(NSString *)token
           completion:(void (^)(NSDictionary * _Nullable info, NSError * _Nullable error))completion;

/// Full flow: getStickerSet -> getFile -> download -> convert -> save.
/// Files are written into ZDY's local-favorites layout so the original
/// LocalEmoji panel can see them:
///   Library/Preferences/MemePlugin/local_favorites/<category>/<md5>.<ext>
///   Library/Preferences/MemePlugin/local_favorites/<category>缩略图/<md5>.jpg|.gif
+ (void)fetchPack:(NSString *)input
            token:(NSString *)token
         progress:(nullable TGStickerProgress)progress
       completion:(nullable TGStickerCompletion)completion;

+ (void)fetchPack:(NSString *)input
            token:(NSString *)token
             mode:(TGStickerImportMode)mode
         progress:(nullable TGStickerProgress)progress
       completion:(nullable TGStickerCompletion)completion;

/// Fast mode saves video stickers as Telegram's static preview so the pack
/// shows up immediately. This converts them to animated GIFs in the
/// background and swaps the files in place. Entries come from
/// info[@"_pendingUpgrade"].
+ (void)upgradePendingStickers:(NSArray<NSDictionary *> *)pending
                      category:(NSString *)category
                      progress:(nullable TGStickerProgress)progress
                    completion:(nullable void (^)(NSInteger upgraded))completion;

/// Bot inbox: anything you send to your own bot (a sticker, a sticker pack
/// item, a .tgs/.webm/.webp file, a photo) is downloaded into the panel.
/// Stickers that belong to a pack land in a category named after the pack;
/// loose ones land in "TG收件箱".
+ (BOOL)inboxEnabled;
+ (void)setInboxEnabled:(BOOL)enabled;
+ (NSString *)inboxCategory;

/// Long-polling loop. One HTTP request is held open for ~25s and returns the
/// moment a message arrives, so idle cost is ~1 request/25s and delivery is
/// instant. Safe to call repeatedly; stops itself when the app is backgrounded
/// or the inbox is disabled.
+ (void)startInboxPolling;
+ (void)stopInboxPolling;
+ (BOOL)inboxPolling;

/// The inbox needs your own bot: getUpdates is exclusive per bot, so the shared
/// bundled token would make installs steal each other's messages. The first
/// account that messages your bot becomes the only accepted sender.
+ (BOOL)inboxPaired;
+ (void)resetInboxOwner;

/// One-shot drain (manual "从机器人拉取新表情"), no long hold.
/// Completion runs on the main queue with the number of new files.
+ (void)fetchInboxWithCompletion:(nullable void (^)(NSInteger added, NSError * _Nullable error))completion;

/// Generic Bot API call. Returns the full JSON object (with "ok"/"result").
+ (nullable NSDictionary *)callBotMethod:(NSString *)method
                                   token:(NSString *)token
                                  params:(nullable NSDictionary<NSString *, NSString *> *)params
                                   error:(NSError * _Nullable * _Nullable)error;

/// Built-in favorites category.
+ (NSString *)favoritesCategory;

/// Categories (NSUserDefaults key com.custom.localemoji.categories).
+ (NSArray<NSString *> *)categories;
+ (void)ensureCategory:(NSString *)name;
+ (void)removeCategory:(NSString *)name;
+ (void)renameCategory:(NSString *)oldName to:(NSString *)newName;
+ (NSArray<NSString *> *)filesInCategory:(NSString *)category;
+ (NSString *)thumbnailPathForFile:(NSString *)file category:(NSString *)category;

/// ZDY-compatible roots.
+ (NSString *)localFavoritesRoot;
+ (NSString *)categoryDirectory:(NSString *)category;
+ (NSString *)thumbnailDirectory:(NSString *)category;

@end

NS_ASSUME_NONNULL_END
