#import "LELocalEmojiPageView.h"
#import "LEEmojiCell.h"
#import "TGStickerFetcher.h"
#import "WXEmoticonSender.h"
#import "LESettingsSheet.h"
#import "LEToast.h"
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>

static NSString * const kLECellID = @"LEEmojiCell";
static NSString * const kLECategoryKey = @"leCategory";

/// Decode a thumbnail at the size the cell actually draws it. Loading the full
/// 320px GIF/JPEG for every cell was the main reason opening a big category
/// felt slow, and it kept every decoded frame in memory.
static UIImage *LELoadThumbnail(NSString *path, CGFloat maxPixel) {
    if (!path.length) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return [UIImage imageWithContentsOfFile:path];
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(maxPixel, 32.0)),
    });
    CFRelease(src);
    if (!cg) return [UIImage imageWithContentsOfFile:path];
    UIImage *image = [UIImage imageWithCGImage:cg scale:[UIScreen mainScreen].scale orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return image;
}

/// UIImage does not animate raw GIF data by itself — imageWithData: gives you a
/// single frame. The grid used to load the static .jpg thumbnail, so every
/// imported sticker looked frozen. Build a real animated UIImage from the GIF
/// frames instead (capped, downscaled), and cache it by path.
static UIImage *LELoadAnimatedImage(NSString *path, CGFloat maxPixel) {
    if (!path.length) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!src) return nil;

    size_t count = CGImageSourceGetCount(src);
    if (count <= 1) {
        CFRelease(src);
        return nil;
    }

    size_t step = (count + 23) / 24;   // at most 24 frames in the grid
    if (step < 1) step = 1;
    CGFloat target = MAX(maxPixel, 48.0);

    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    NSTimeInterval total = 0;
    for (size_t i = 0; i < count; i += step) {
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, i, NULL);
        if (cg) {
            size_t w = CGImageGetWidth(cg);
            size_t h = CGImageGetHeight(cg);
            if (w > target) {
                size_t nw = (size_t)target;
                size_t nh = (size_t)lround((double)h * (double)nw / (double)w);
                if (nh < 1) nh = 1;
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                CGContextRef ctx = CGBitmapContextCreate(NULL, nw, nh, 8, 0, cs,
                                                         kCGImageAlphaPremultipliedLast);
                CGColorSpaceRelease(cs);
                if (ctx) {
                    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                    CGContextDrawImage(ctx, CGRectMake(0, 0, nw, nh), cg);
                    CGImageRef scaled = CGBitmapContextCreateImage(ctx);
                    CGContextRelease(ctx);
                    if (scaled) {
                        [frames addObject:[UIImage imageWithCGImage:scaled]];
                        CGImageRelease(scaled);
                    }
                }
            } else {
                [frames addObject:[UIImage imageWithCGImage:cg]];
            }
            CGImageRelease(cg);
        }

        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
        double delay = 0.1;
        if (props) {
            NSDictionary *dict = CFBridgingRelease(props);
            NSDictionary *gif = dict[(NSString *)kCGImagePropertyGIFDictionary];
            id value = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime]
                       ?: gif[(NSString *)kCGImagePropertyGIFDelayTime];
            if ([value respondsToSelector:@selector(doubleValue)] && [value doubleValue] > 0.01) {
                delay = [value doubleValue];
            }
        }
        total += delay;
    }
    CFRelease(src);

    if (frames.count < 2) return nil;
    return [UIImage animatedImageWithImages:frames duration:MAX(total, 0.1)];
}

@interface LELocalEmojiPageView () <UICollectionViewDelegate, UICollectionViewDataSource, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIScrollView *categoryScrollView;
@property (nonatomic, strong) NSMutableArray<UIButton *> *categoryButtons;
@property (nonatomic, strong) UIStackView *categoryStack;
@property (nonatomic, strong) UICollectionView *grid;
@property (nonatomic, strong) NSMutableArray<NSString *> *paths;
@property (nonatomic, strong) NSCache *imageCache;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UILongPressGestureRecognizer *panelLongPress;
@property (nonatomic, strong) dispatch_queue_t thumbQueue;
@property (nonatomic, assign) NSInteger importReceived;
@end

@implementation LELocalEmojiPageView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _paths = [NSMutableArray array];
        _categoryButtons = [NSMutableArray array];
        _imageCache = [[NSCache alloc] init];
        // Animated frames are much heavier than stills, so keep the cache
        // small; re-decoding a 120px GIF is cheap.
        _imageCache.countLimit = 60;
        _thumbQueue = dispatch_queue_create("org.wxtg.tweak.thumbs", DISPATCH_QUEUE_SERIAL);
        _currentCategory = @"默认";
        [self setupUI];
        [self reloadCategories];
        [self reloadForCurrentCategory];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(favoritesDidChange)
                                                     name:@"LocalEmoji_FavoritesDidChange"
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(importStarted:)
                                                     name:@"LocalEmoji_ImportStarted"
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(importProgress:)
                                                     name:@"LocalEmoji_ImportProgress"
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(stickerUpgraded:)
                                                     name:@"LocalEmoji_StickerUpgraded"
                                                   object:nil];
    }
    return self;
}

- (instancetype)init {
    return [self initWithFrame:CGRectMake(0, 0, 375, 260)];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) return;

    // Re-read the directory every time the panel appears. Imports run in the
    // background (and the panel view is destroyed when the panel closes), so
    // without this the grid kept showing whatever it had cached at init —
    // which is why new stickers only appeared after restarting WeChat.
    [self.imageCache removeAllObjects];
    [self reloadCategories];
    [self reloadForCurrentCategory];

    // Opening the panel is a natural moment to make sure the long-poll loop is
    // alive. It is idempotent: if a poll is already parked on the server this
    // returns immediately.
    if (![TGStickerFetcher inboxEnabled]) return;
    // The first sender to a bound personal bot becomes the inbox owner.
    [TGStickerFetcher startInboxPolling];
}

#pragma mark - UI

- (void)setupUI {
    self.backgroundColor = [UIColor clearColor];

    self.categoryScrollView = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 16, self.bounds.size.width, 35)];
    self.categoryScrollView.backgroundColor = [UIColor clearColor];
    self.categoryScrollView.showsHorizontalScrollIndicator = NO;
    self.categoryScrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self addSubview:self.categoryScrollView];

    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    layout.itemSize = CGSizeMake(60, 60);
    layout.minimumInteritemSpacing = 6;
    layout.minimumLineSpacing = 6;
    layout.sectionInset = UIEdgeInsetsMake(8, 8, 8, 8);

    self.grid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    self.grid.backgroundColor = [UIColor clearColor];
    self.grid.delegate = self;
    self.grid.dataSource = self;
    self.grid.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.grid.alwaysBounceVertical = YES;
    [self.grid registerClass:[LEEmojiCell class] forCellWithReuseIdentifier:kLECellID];
    [self addSubview:self.grid];

    self.emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.emptyLabel.text = @"暂无表情\n点 + 打开收件箱，发给机器人即可自动导入";
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.font = [UIFont systemFontOfSize:14.0];
    self.emptyLabel.textColor = [UIColor secondaryLabelColor];
    self.emptyLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.emptyLabel.hidden = YES;
    [self addSubview:self.emptyLabel];

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handlePanelLongPress:)];
    longPress.minimumPressDuration = 0.6;
    longPress.delegate = self;
    self.panelLongPress = longPress;
    [self addGestureRecognizer:longPress];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    self.categoryScrollView.frame = CGRectMake(0, 16, width, 35);
    self.grid.frame = CGRectMake(0, 59, width, MAX(0, height - 59));
    self.emptyLabel.frame = CGRectMake(24, 70, width - 48, MAX(0, height - 90));
}

#pragma mark - Categories

- (UIButton *)createCategoryButton:(NSString *)title x:(CGFloat)x {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:13.0];
    button.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    button.titleLabel.numberOfLines = 1;
    button.contentEdgeInsets = UIEdgeInsetsMake(0, 12, 0, 12);
    button.layer.cornerRadius = 14.0;
    button.layer.masksToBounds = YES;
    [button setBackgroundColor:[UIColor colorWithWhite:1.0 alpha:0.08]];
    [button setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [button addTarget:self action:@selector(categoryTapped:) forControlEvents:UIControlEventTouchUpInside];

    CGSize fit = [title sizeWithAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13.0]}];
    CGFloat buttonWidth = MIN(MAX(48.0, fit.width + 24.0), 160.0);
    [button.widthAnchor constraintEqualToConstant:buttonWidth].active = YES;
    [button.heightAnchor constraintEqualToConstant:28.0].active = YES;

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleCategoryLongPress:)];
    longPress.minimumPressDuration = 0.5;
    [button addGestureRecognizer:longPress];
    return button;
}

- (void)reloadCategories {
    for (UIButton *button in self.categoryButtons) [button removeFromSuperview];
    [self.categoryButtons removeAllObjects];

    [self.categoryStack removeFromSuperview];
    self.categoryStack = [[UIStackView alloc] init];
    self.categoryStack.axis = UILayoutConstraintAxisHorizontal;
    self.categoryStack.alignment = UIStackViewAlignmentCenter;
    self.categoryStack.spacing = 8.0;
    self.categoryStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.categoryScrollView addSubview:self.categoryStack];

    [NSLayoutConstraint activateConstraints:@[
        [self.categoryStack.leadingAnchor constraintEqualToAnchor:self.categoryScrollView.leadingAnchor constant:10.0],
        [self.categoryStack.topAnchor constraintEqualToAnchor:self.categoryScrollView.topAnchor constant:4.0],
        [self.categoryStack.heightAnchor constraintEqualToConstant:28.0],
    ]];

    NSArray<NSString *> *categories = [TGStickerFetcher categories];
    for (NSString *name in categories) {
        UIButton *button = [self createCategoryButton:name x:0];
        objc_setAssociatedObject(button, (__bridge const void *)kLECategoryKey, name, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.categoryStack addArrangedSubview:button];
        [self.categoryButtons addObject:button];
    }

    UIButton *plus = [UIButton buttonWithType:UIButtonTypeSystem];
    [plus setTitle:@"+" forState:UIControlStateNormal];
    plus.titleLabel.font = [UIFont boldSystemFontOfSize:18.0];
    plus.layer.cornerRadius = 14.0;
    plus.layer.masksToBounds = YES;
    plus.layer.borderWidth = 1.0;
    plus.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.5].CGColor;
    [plus setBackgroundColor:[UIColor colorWithWhite:1.0 alpha:0.08]];
    [plus setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [plus addTarget:self action:@selector(plusTapped:) forControlEvents:UIControlEventTouchUpInside];
    [plus.widthAnchor constraintEqualToConstant:40.0].active = YES;
    [plus.heightAnchor constraintEqualToConstant:28.0].active = YES;
    [self.categoryStack addArrangedSubview:plus];

    self.categoryScrollView.showsHorizontalScrollIndicator = NO;
    self.categoryScrollView.alwaysBounceHorizontal = YES;
    [self.categoryScrollView layoutIfNeeded];
    [self.categoryStack layoutIfNeeded];
    CGFloat contentWidth = CGRectGetMaxX(self.categoryStack.frame) + 12.0;
    if (contentWidth < self.categoryScrollView.bounds.size.width) {
        contentWidth = self.categoryScrollView.bounds.size.width;
    }
    self.categoryScrollView.contentSize = CGSizeMake(contentWidth, 35.0);
    [self updateSelection];
}

- (void)updateSelection {
    for (UIButton *button in self.categoryButtons) {
        NSString *name = objc_getAssociatedObject(button, (__bridge const void *)kLECategoryKey);
        BOOL selected = [name isEqualToString:self.currentCategory];
        button.backgroundColor = selected
            ? [UIColor colorWithRed:0.16 green:0.55 blue:0.92 alpha:0.35]
            : [UIColor colorWithWhite:1.0 alpha:0.08];
        [button setTitleColor:selected ? [UIColor systemBlueColor] : [UIColor labelColor]
                     forState:UIControlStateNormal];
    }
}

- (void)categoryTapped:(UIButton *)button {
    NSString *name = objc_getAssociatedObject(button, (__bridge const void *)kLECategoryKey);
    if (!name.length || [name isEqualToString:self.currentCategory]) return;
    self.currentCategory = name;
    [self updateSelection];
    [self reloadForCurrentCategory];
}

- (void)handleCategoryLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIButton *button = (UIButton *)gesture.view;
    NSString *name = objc_getAssociatedObject(button, (__bridge const void *)kLECategoryKey);
    if (!name.length) return;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重命名" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self promptText:@"重命名分类" message:nil placeholder:@"新名称" initial:name secure:NO handler:^(NSString *text) {
            [TGStickerFetcher renameCategory:name to:text];
            if ([self.currentCategory isEqualToString:name]) self.currentCategory = text;
            [self reloadCategories];
            [self reloadForCurrentCategory];
        }];
    }]];
    if (![name isEqualToString:@"默认"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"删除分类" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [TGStickerFetcher removeCategory:name];
            if ([self.currentCategory isEqualToString:name]) self.currentCategory = @"默认";
            [self reloadCategories];
            [self reloadForCurrentCategory];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    UIViewController *host = [self le_hostController];
    sheet.popoverPresentationController.sourceView = button;
    sheet.popoverPresentationController.sourceRect = button.bounds;
    [host presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - Data



- (void)reloadForCurrentCategory {
    [self.paths removeAllObjects];
    [self.paths addObjectsFromArray:[TGStickerFetcher filesInCategory:self.currentCategory]];
    self.emptyLabel.hidden = self.paths.count > 0;
    [self.grid reloadData];
}

- (void)favoritesDidChange {
    [self.imageCache removeAllObjects];
    [self reloadForCurrentCategory];
}

#pragma mark - Streaming import

- (void)importStarted:(NSNotification *)note {
    NSString *category = note.userInfo[@"category"];
    if (!category.length) return;
    // Jump to the incoming pack so the stickers are visible as they land,
    // instead of appearing only after the panel is reopened.
    if (![self.currentCategory isEqualToString:category]) {
        self.currentCategory = category;
        [self reloadCategories];
        [self reloadForCurrentCategory];
    }
    NSInteger total = [note.userInfo[@"total"] integerValue];
    self.importReceived = 0;
    [LEToast showProgress:(total > 0
        ? [NSString stringWithFormat:@"导入中 0/%ld", (long)total]
        : @"导入中…")];
}

- (void)importProgress:(NSNotification *)note {
    NSString *category = note.userInfo[@"category"];
    NSString *path = note.userInfo[@"path"];
    if (!path.length) return;

    // Only touch the UI if this is the category on screen; otherwise the data
    // is already on disk and will be picked up when the user switches to it.
    if (category.length && ![self.currentCategory isEqualToString:category]) return;

    if (![self.paths containsObject:path]) {
        [self.paths addObject:path];
        [self.paths sortUsingSelector:@selector(compare:)];
        self.emptyLabel.hidden = YES;
        [self.grid reloadData];
    }

    self.importReceived++;
    [LEToast updateProgress:[NSString stringWithFormat:@"导入中 %ld 个…", (long)self.importReceived]];
}

- (void)stickerUpgraded:(NSNotification *)note {
    NSString *path = note.userInfo[@"path"];
    if (!path.length) return;
    // Drop the cached still frame for that file only, then re-decode it.
    [self.imageCache removeObjectForKey:path];

    NSString *category = note.userInfo[@"category"];
    if (category.length && ![self.currentCategory isEqualToString:category]) return;

    NSInteger index = (NSInteger)[self.paths indexOfObject:path];
    if (index == NSNotFound) return;
    NSIndexPath *indexPath = [NSIndexPath indexPathForItem:index inSection:0];
    LEEmojiCell *cell = (LEEmojiCell *)[self.grid cellForItemAtIndexPath:indexPath];
    if (!cell) return;

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.thumbQueue, ^{
        UIImage *animated = LELoadAnimatedImage(path, 120.0);
        if (!animated) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self.imageCache setObject:animated forKey:path];
            NSInteger current = (NSInteger)[self.paths indexOfObject:path];
            if (current == NSNotFound) return;
            LEEmojiCell *visible = (LEEmojiCell *)[self.grid
                cellForItemAtIndexPath:[NSIndexPath indexPathForItem:current inSection:0]];
            if (visible) [visible showImage:animated];
        });
    });
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return self.paths.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView
                  cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:kLECellID
                                                                           forIndexPath:indexPath];
    LEEmojiCell *panelCell = (LEEmojiCell *)cell;
    NSString *path = self.paths[indexPath.item];
    UIImage *cached = [self.imageCache objectForKey:path];
    if (cached) {
        [panelCell showImage:cached];
    } else {
        [panelCell showImage:nil];
        NSString *category = self.currentCategory;
        NSIndexPath *indexPathCopy = [indexPath copy];
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.thumbQueue, ^{
            // Animated first: the whole point of importing a GIF is that it
            // moves. Only fall back to the static thumbnail when the file has
            // a single frame.
            UIImage *loaded = LELoadAnimatedImage(path, 120.0);
            if (!loaded) {
                NSString *thumb = [TGStickerFetcher thumbnailPathForFile:path
                                                                category:category];
                loaded = LELoadThumbnail(thumb ?: path, 120.0);
            }
            if (!loaded) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                [self.imageCache setObject:loaded forKey:path];
                if (![self.currentCategory isEqualToString:category]) return;
                if (indexPathCopy.item >= (NSInteger)self.paths.count) return;
                if (![self.paths[indexPathCopy.item] isEqualToString:path]) return;
                LEEmojiCell *visible = (LEEmojiCell *)[self.grid cellForItemAtIndexPath:indexPathCopy];
                if (visible) [self applyCached:loaded toCell:visible];
            });
        });
    }
    if (!panelCell.gestureRecognizers.count) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleCellLongPress:)];
        longPress.minimumPressDuration = 0.5;
        [panelCell addGestureRecognizer:longPress];
    }
    return panelCell;
}

- (void)applyCached:(UIImage *)image toCell:(LEEmojiCell *)cell {
    [cell showImage:image];
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSString *path = self.paths[indexPath.item];
    if (self.sendHandler) {
        self.sendHandler(path);
        return;
    }
    NSError *error = nil;
    if (![WXEmoticonSender sendFileAtPath:path error:&error]) {
        [self toast:error.localizedDescription ?: @"发送失败"];
    }
}

#pragma mark - Long press

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == self.panelLongPress) {
        if ([touch.view isDescendantOfView:self.grid]) return NO;
        if ([touch.view isDescendantOfView:self.categoryScrollView]) return NO;
    }
    return YES;
}

- (void)handlePanelLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    [self showAddMenu];
}

- (void)plusTapped:(UIButton *)sender {
    [self showAddMenu];
}

- (void)showAddMenu {
    // Custom card instead of UIAlertController: the system sheet's title and
    // buttons are far too large for this panel, and the inbox hint needs a
    // small two-line footnote that ActionSheet cannot style.
    __weak typeof(self) weakSelf = self;
    [LESettingsSheet presentFrom:[self le_hostController]
                          onBind:^{
        __strong typeof(weakSelf) self = weakSelf;
        [self promptBindBot];
    }
                        onChange:^(BOOL enabled) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (enabled) {
            [self.imageCache removeAllObjects];
            [self reloadCategories];
            [self reloadForCurrentCategory];
        }
    }];
}


- (void)promptBindBot {
    [self promptText:@"绑定机器人"
             message:@"在 @BotFather 创建机器人并粘贴 Token。留空确认可解除绑定。"
         placeholder:@"Telegram Bot Token"
             initial:nil
              secure:YES
             handler:^(NSString *text) {
        if (!text.length) {
            [TGStickerFetcher setDefaultBotToken:@""];
            [self toast:@"已解除机器人绑定"];
            return;
        }
        [self showHUD:@"验证 Token…"];
        [TGStickerFetcher validateToken:text completion:^(NSString *username, NSError *error) {
            [self hideHUD];
            if (error) {
                [self toast:[NSString stringWithFormat:@"Token 无效：%@", error.localizedDescription ?: @""]];
                return;
            }
            [TGStickerFetcher setDefaultBotToken:text];
            NSString *name = username.length ? [@"@" stringByAppendingString:username] : @"机器人";
            [self toast:[NSString stringWithFormat:@"已绑定 %@", name]];
        }];
    }];
}

#pragma mark - Cell long press

- (void)collectionView:(UICollectionView *)collectionView
    didHighlightItemAtIndexPath:(NSIndexPath *)indexPath {}

- (void)handleCellLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    LEEmojiCell *cell = (LEEmojiCell *)gesture.view;
    NSIndexPath *indexPath = [self.grid indexPathForCell:cell];
    if (!indexPath || indexPath.item >= (NSInteger)self.paths.count) return;
    NSString *path = self.paths[indexPath.item];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"表情操作"
                                                                   message:path.lastPathComponent
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"发送" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        if (self.sendHandler) {
            self.sendHandler(path);
            return;
        }
        NSError *error = nil;
        if (![WXEmoticonSender sendFileAtPath:path error:&error]) {
            [self toast:error.localizedDescription ?: @"发送失败"];
        }
    }]];
    BOOL inFavorites = [self.currentCategory isEqualToString:[TGStickerFetcher favoritesCategory]];
    if (inFavorites) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消收藏" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            NSString *thumb = [TGStickerFetcher thumbnailPathForFile:path category:self.currentCategory];
            if (thumb) [[NSFileManager defaultManager] removeItemAtPath:thumb error:nil];
            [self reloadForCurrentCategory];
            [self toast:@"已取消收藏"];
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"收藏" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self favoritePath:path];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"移动到分类" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self promptMovePath:path];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        NSString *thumb = [TGStickerFetcher thumbnailPathForFile:path category:self.currentCategory];
        if (thumb) [[NSFileManager defaultManager] removeItemAtPath:thumb error:nil];
        [self reloadForCurrentCategory];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = cell;
    sheet.popoverPresentationController.sourceRect = cell.bounds;
    [[self le_hostController] presentViewController:sheet animated:YES completion:nil];
}

- (void)favoritePath:(NSString *)path {
    NSString *favorites = [TGStickerFetcher favoritesCategory];
    [TGStickerFetcher ensureCategory:favorites];

    NSString *destDir = [TGStickerFetcher categoryDirectory:favorites];
    NSString *dest = [destDir stringByAppendingPathComponent:path.lastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dest]) {
        NSError *error = nil;
        if (![fm copyItemAtPath:path toPath:dest error:&error]) {
            [self toast:@"收藏失败"];
            return;
        }
        [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                            NSFilePosixPermissions: @(0644)}
             ofItemAtPath:dest error:nil];
    }

    NSString *thumb = [TGStickerFetcher thumbnailPathForFile:path category:self.currentCategory];
    if (thumb.length) {
        NSString *thumbDir = [TGStickerFetcher thumbnailDirectory:favorites];
        NSString *destThumb = [thumbDir stringByAppendingPathComponent:thumb.lastPathComponent];
        if (![fm fileExistsAtPath:destThumb]) {
            [fm copyItemAtPath:thumb toPath:destThumb error:nil];
            [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                                NSFilePosixPermissions: @(0644)}
                 ofItemAtPath:destThumb error:nil];
        }
    }

    [self reloadCategories];
    [self toast:@"✓ 已收藏到「我的收藏」"];
}

- (void)promptMovePath:(NSString *)path {
    NSArray *categories = [TGStickerFetcher categories];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"移动到"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in categories) {
        if ([name isEqualToString:self.currentCategory]) continue;
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *dest = [[TGStickerFetcher categoryDirectory:name]
                              stringByAppendingPathComponent:path.lastPathComponent];
            NSError *error = nil;
            [[NSFileManager defaultManager] moveItemAtPath:path toPath:dest error:&error];
            if (error) { [self toast:@"移动失败"]; return; }
            NSString *thumb = [TGStickerFetcher thumbnailPathForFile:path category:self.currentCategory];
            if (thumb) {
                NSString *destThumb = [[TGStickerFetcher thumbnailDirectory:name]
                                       stringByAppendingPathComponent:thumb.lastPathComponent];
                [[NSFileManager defaultManager] moveItemAtPath:thumb toPath:destThumb error:nil];
            }
            [self reloadForCurrentCategory];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self;
    sheet.popoverPresentationController.sourceRect = self.bounds;
    [[self le_hostController] presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - Helpers

- (UIViewController *)le_hostController {
    UIResponder *responder = self;
    while (responder && ![responder isKindOfClass:[UIViewController class]]) {
        responder = responder.nextResponder;
    }
    UIViewController *current = (UIViewController *)responder;
    if (!current) current = self.window.rootViewController;
    while (current.presentedViewController) current = current.presentedViewController;
    return current;
}

- (void)promptText:(NSString *)title
           message:(NSString *)message
       placeholder:(NSString *)placeholder
           initial:(NSString *)initial
            secure:(BOOL)secure
           handler:(void (^)(NSString *text))handler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = placeholder;
        tf.text = initial ?: @"";
        tf.secureTextEntry = secure;
        if (secure) {
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        }
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *text = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (text.length || secure) handler(text ?: @"");
    }]];
    [[self le_hostController] presentViewController:alert animated:YES completion:nil];
}

- (void)hideHUD {
    for (UIView *view in [self.window subviews]) {
        if (view.tag == 0x4C454855) [view removeFromSuperview];
    }
}

- (UIView *)showHUD:(NSString *)text {
    [self hideHUD];

    // Compact pill instead of the old 220×80 box: the top overlay was bigger
    // than the content it announced and covered the sticker row.
    UIFont *font = [UIFont systemFontOfSize:11.0];
    CGSize limit = CGSizeMake(240.0, CGFLOAT_MAX);
    NSDictionary *attrs = @{NSFontAttributeName: font};
    CGRect textRect = [text boundingRectWithSize:limit
                                         options:NSStringDrawingUsesLineFragmentOrigin
                                      attributes:attrs
                                         context:nil];
    CGFloat textWidth = MIN(MAX(ceil(textRect.size.width), 60.0), 240.0);
    CGFloat textHeight = MAX(ceil(textRect.size.height), 14.0);
    CGFloat paddingX = 10.0;
    CGFloat paddingY = 5.0;
    CGFloat width = textWidth + paddingX * 2.0;
    CGFloat height = textHeight + paddingY * 2.0;

    UIView *hud = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    hud.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
    hud.layer.cornerRadius = height / 2.0;
    hud.tag = 0x4C454855; // LEHU

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(paddingX, paddingY, textWidth, textHeight)];
    label.textColor = [UIColor whiteColor];
    label.font = font;
    label.numberOfLines = 2;
    label.textAlignment = NSTextAlignmentCenter;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.text = text;
    label.tag = 101;
    [hud addSubview:label];

    CGFloat safeTop = self.window.safeAreaInsets.top;
    if (safeTop <= 0) safeTop = 44.0;
    hud.frame = CGRectMake((self.window.bounds.size.width - width) / 2.0,
                           safeTop + 4.0, width, height);
    [self.window addSubview:hud];
    return hud;
}

- (void)updateHUD:(UIView *)hud text:(NSString *)text {
    UILabel *label = (UILabel *)[hud viewWithTag:101];
    if ([label isKindOfClass:[UILabel class]]) label.text = text;
}

- (void)toast:(NSString *)text {
    if (!text.length) return;
    // Same small pill everywhere, so the notice never covers the sticker row.
    [LEToast show:text];
}

@end
