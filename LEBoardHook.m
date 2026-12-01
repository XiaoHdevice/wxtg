#import "LEBoardHook.h"
#import "LELocalEmojiPageView.h"
#import "LELocalEmojiPanelCell.h"
#import "LEFavoriteHelper.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

typedef void (*VoidIdFn)(id, SEL, id);
typedef void (*VoidIdBoolFn)(id, SEL, id, BOOL);
typedef id (*IdIdFn)(id, SEL, id);
typedef id (*IdIdIdFn)(id, SEL, id, id);
typedef id (*IdVoidFn)(id, SEL);

static NSString * const kLEPid = @"LOCAL_EMOJI_FAV";
static VoidIdFn gOrigSetInnerTabItems;
typedef void (*VoidVoidFn)(id, SEL);
static VoidVoidFn gOrigReloadData;
static VoidVoidFn gOrigLayoutSubviews;
static IdIdFn gOrigSectionInfoForPid;
static VoidIdFn gOrigSetPageArray;
static VoidIdBoolFn gOrigSetPageArrayShow;
static IdIdIdFn gOrigCellForItem;
static IdIdFn gOrigPageViewForSection;

static NSMutableDictionary<NSString *, NSValue *> *gMenuOrigins;
static const void *kLEOriginalKey = &kLEOriginalKey;

static Class LEFindClass(NSArray<NSString *> *candidates) {
    for (NSString *name in candidates) {
        Class cls = NSClassFromString(name);
        if (cls) return cls;
    }
    return Nil;
}

static id LEValue(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static BOOL LEPidIsLocal(id pageWrap) {
    id pid = LEValue(pageWrap, @"_pid");
    return [pid isKindOfClass:[NSString class]] && [pid isEqualToString:kLEPid];
}

static void LEReloadCollection(id controller) {
    id collection = LEValue(controller, @"_collectionView");
    if ([collection respondsToSelector:@selector(reloadData)]) [collection reloadData];
}


#pragma mark - Emoji message favorite menu

static id LEAppendFavoriteMenu(id cell, SEL _cmd) {
    IdVoidFn original = NULL;
    if (!gMenuOrigins) gMenuOrigins = [NSMutableDictionary dictionary];
    for (Class cls = [cell class]; cls; cls = class_getSuperclass(cls)) {
        NSValue *value = gMenuOrigins[NSStringFromClass(cls)];
        if (value) { original = (IdVoidFn)value.pointerValue; break; }
    }

    NSArray *items = original ? original(cell, _cmd) : @[];
    if (![items isKindOfClass:[NSArray class]]) items = @[];
    NSMutableArray *result = [items mutableCopy];

    for (id item in result) {
        NSString *title = nil;
        @try { title = [item valueForKey:@"_title"]; } @catch (__unused NSException *e) {}
        if (![title isKindOfClass:[NSString class]]) {
            @try { title = [item valueForKey:@"title"]; } @catch (__unused NSException *e) {}
        }
        if ([title isKindOfClass:[NSString class]] && [title isEqualToString:@"收藏"]) return result;
    }

    Class itemClass = NSClassFromString(@"MMMenuItem");
    if (!itemClass) return result;

    SEL initSel = NSSelectorFromString(@"initWithTitle:");
    if (![itemClass instancesRespondToSelector:initSel]) return result;
    id item = ((id (*)(id, SEL, id))objc_msgSend)([itemClass alloc], initSel, @"收藏");
    if (!item) return result;

    [item setValue:cell forKey:@"_target"];
    [item setValue:@1004 forKey:@"_menuType"];
    Ivar action = class_getInstanceVariable([item class], "_action");
    if (action) {
        SEL actionSel = NSSelectorFromString(@"onLocalEmojiFavorite:");
        memcpy((char *)(__bridge void *)item + ivar_getOffset(action), &actionSel, sizeof(SEL));
    }
    [result addObject:item];
    return result;
}

static id LEHookMenuEmoticon(id self, SEL _cmd) { return LEAppendFavoriteMenu(self, _cmd); }
static id LEHookMenuAppEmoticon(id self, SEL _cmd) { return LEAppendFavoriteMenu(self, _cmd); }

static void LEInstallFavoriteHooks(void) {
    if (!gMenuOrigins) gMenuOrigins = [NSMutableDictionary dictionary];

    NSArray *names = @[@"EmoticonMessageCellView", @"AppEmoticonMessageCellView"];
    NSArray<NSValue *> *hooks = @[[NSValue valueWithPointer:(const void *)LEHookMenuEmoticon],
                                   [NSValue valueWithPointer:(const void *)LEHookMenuAppEmoticon]];

    for (NSUInteger i = 0; i < names.count; i++) {
        Class cls = NSClassFromString(names[i]);
        if (!cls) continue;

        SEL menuSel = NSSelectorFromString(@"operationMenuItems");
        Method method = class_getInstanceMethod(cls, menuSel);
        if (method) {
            IMP original = method_getImplementation(method);
            gMenuOrigins[NSStringFromClass(cls)] = [NSValue valueWithPointer:(const void *)original];
            method_setImplementation(method, (IMP)hooks[i].pointerValue);
        }

        SEL actionSel = NSSelectorFromString(@"onLocalEmojiFavorite:");
        if (!class_getInstanceMethod(cls, actionSel)) {
            class_addMethod(cls, actionSel,
                            imp_implementationWithBlock(^(id self, id sender) {
                                [LEFavoriteHelper favoriteCell:self];
                            }), "v@:@");
        }
    }
}

#pragma mark - Tab bar

static __weak id gLETabBar = nil;
static NSTimer *gLEIconTimer = nil;

/// Tab icons are drawn at 22pt: WeChat's tab bar is ~30pt tall, and a
/// full-cell icon looked like a giant blob next to the other small tabs.
static const CGFloat kLEIconSide = 22.0;

/// Pre-rendered 22pt glyph with the colour already baked in.
/// Both the host's own image view and our fallback overlay use this exact
/// bitmap, so whichever one survives the cell rebuild the tab looks the same —
/// and it cannot be re-tinted, because it is AlwaysOriginal.
static UIImage *LEIconImage(BOOL selected) {
    static UIImage *normal = nil;
    static UIImage *chosen = nil;
    if (selected && chosen) return chosen;
    if (!selected && normal) return normal;

    CGFloat side = kLEIconSide;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx) {
        UIColor *color = selected ? [UIColor systemBlueColor]
                                  : [UIColor colorWithWhite:0.62 alpha:1.0];
        [color setStroke];
        [color setFill];
        CGFloat line = MAX(1.2, side * 0.075);
        CGFloat inset = line / 2.0 + side * 0.06;
        CGContextSetLineWidth(ctx, line);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(CGRectMake(0, 0, side, side), inset, inset));
        CGFloat eye = MAX(1.6, side * 0.10);
        CGFloat eyeY = side * 0.40;
        CGContextFillEllipseInRect(ctx, CGRectMake(side * 0.32 - eye / 2.0, eyeY, eye, eye));
        CGContextFillEllipseInRect(ctx, CGRectMake(side * 0.68 - eye / 2.0, eyeY, eye, eye));
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextMoveToPoint(ctx, side * 0.30, side * 0.60);
        CGContextAddQuadCurveToPoint(ctx, side * 0.50, side * 0.80, side * 0.70, side * 0.60);
        CGContextStrokePath(ctx);
    }
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (selected) chosen = image;
    else normal = image;
    return image;
}

/// Draws the tab glyph with Core Graphics instead of an image.
/// Every previous attempt failed for the same reason: whatever UIImage we hand
/// to the host gets re-tinted, re-scaled or dropped. A view that paints itself
/// in `drawRect:` cannot be affected by any of that.
@interface LEIconView : UIView
@property (nonatomic, assign) BOOL isSelected;
@end

@implementation LEIconView

- (void)setIsSelected:(BOOL)isSelected {
    if (_isSelected == isSelected) return;
    _isSelected = isSelected;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGRect bounds = self.bounds;
    CGFloat side = MIN(bounds.size.width, bounds.size.height);
    if (side < 6.0) return;
    CGRect box = CGRectMake((bounds.size.width - side) / 2.0,
                            (bounds.size.height - side) / 2.0, side, side);

    UIColor *color = self.isSelected ? [UIColor systemBlueColor]
                                     : [UIColor colorWithWhite:0.62 alpha:1.0];
    [color setStroke];
    [color setFill];

    CGFloat line = MAX(1.2, side * 0.075);
    CGFloat inset = line / 2.0 + side * 0.06;
    CGContextSetLineWidth(ctx, line);
    CGContextStrokeEllipseInRect(ctx, CGRectInset(box, inset, inset));

    CGFloat eye = MAX(1.6, side * 0.10);
    CGFloat eyeY = CGRectGetMinY(box) + side * 0.40;
    CGContextFillEllipseInRect(ctx, CGRectMake(CGRectGetMinX(box) + side * 0.32 - eye / 2.0,
                                              eyeY, eye, eye));
    CGContextFillEllipseInRect(ctx, CGRectMake(CGRectGetMinX(box) + side * 0.68 - eye / 2.0,
                                              eyeY, eye, eye));

    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextMoveToPoint(ctx, CGRectGetMinX(box) + side * 0.30, CGRectGetMinY(box) + side * 0.60);
    CGContextAddQuadCurveToPoint(ctx,
                                 CGRectGetMinX(box) + side * 0.50, CGRectGetMinY(box) + side * 0.80,
                                 CGRectGetMinX(box) + side * 0.70, CGRectGetMinY(box) + side * 0.60);
    CGContextStrokePath(ctx);
}

@end

/// Paint only the cell's main icon view. Blindly writing every UIImageView in
/// the cell (the old behaviour) wiped out background / selection views and was
/// one of the reasons the tab sometimes looked blank.
static UIImageView *LEPrimaryImageView(UIView *cell) {
    UIImageView *empty = nil;
    CGFloat emptyArea = 0;
    UIImageView *best = nil;
    CGFloat bestArea = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:cell];
    while (stack.count) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (view.tag == 0x54474943) continue;   // our own overlay
        if ([view isKindOfClass:[UIImageView class]]) {
            CGRect frame = view.frame;
            CGFloat area = frame.size.width * frame.size.height;
            if (!((UIImageView *)view).image && area > emptyArea) {
                emptyArea = area;
                empty = (UIImageView *)view;
            }
            if (area > bestArea) { bestArea = area; best = (UIImageView *)view; }
        }
        [stack addObjectsFromArray:view.subviews];
    }
    return empty ?: best;
}

static void LEApplyIconToCell(UIView *cell) {
    if (!cell) return;

    if ([cell isKindOfClass:[UICollectionViewCell class]]) {
        UICollectionViewCell *tabCell = (UICollectionViewCell *)cell;
        // The host paints its selection as a full-cell white rounded rect for
        // unknown package ids. Next to the 22pt system tabs that reads as a
        // big blank block, so drop the host's backgrounds and keep only our
        // glyph (the colour itself marks the selected state).
        tabCell.backgroundView = nil;
        tabCell.selectedBackgroundView = nil;
        tabCell.contentView.backgroundColor = [UIColor clearColor];
        tabCell.backgroundColor = [UIColor clearColor];
    }

    BOOL isSelected = NO;
    if ([cell isKindOfClass:[UICollectionViewCell class]]) {
        isSelected = ((UICollectionViewCell *)cell).selected;
    }
    UIImage *icon = LEIconImage(isSelected);

    // Prefer the host's own image view: it is a real subview, so it survives
    // reloads and reuse — which is why the original ZDY icon never vanished.
    // The overlay is only for cells that have no image view at all, otherwise
    // the two glyphs could sit a few points apart and look doubled.
    UIImageView *imageView = LEPrimaryImageView(cell);
    if (imageView) {
        imageView.image = icon;
        imageView.contentMode = UIViewContentModeCenter;
        imageView.tintColor = nil;
        imageView.hidden = NO;
        UIView *stale = [cell viewWithTag:0x54474943];
        if (stale) [stale removeFromSuperview];
        return;
    }

    LEIconView *overlay = (LEIconView *)[cell viewWithTag:0x54474943];
    if (![overlay isKindOfClass:[LEIconView class]]) {
        [overlay removeFromSuperview];
        overlay = [[LEIconView alloc] init];
        overlay.tag = 0x54474943;
        overlay.backgroundColor = [UIColor clearColor];
        overlay.opaque = NO;
        overlay.userInteractionEnabled = NO;
        overlay.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                   UIViewAutoresizingFlexibleRightMargin |
                                   UIViewAutoresizingFlexibleTopMargin |
                                   UIViewAutoresizingFlexibleBottomMargin;
        [cell addSubview:overlay];
    }

    CGFloat side = MIN(cell.bounds.size.width, cell.bounds.size.height);
    CGFloat iconSide = MIN(kLEIconSide, MAX(side - 4.0, 8.0));
    overlay.frame = CGRectMake((cell.bounds.size.width - iconSide) / 2.0,
                               (cell.bounds.size.height - iconSide) / 2.0,
                               iconSide, iconSide);
    overlay.isSelected = isSelected;
    [overlay setNeedsDisplay];
    overlay.hidden = NO;
    [cell bringSubviewToFront:overlay];
}

static BOOL LECellIsLocalEmoji(UIView *cell) {
    NSArray *keys = @[@"_item", @"item", @"tabItem", @"_tabItem", @"emoticonTabItem"];
    id item = nil;
    for (NSString *key in keys) {
        item = LEValue(cell, key);
        if (item) break;
    }
    id pid = LEValue(item, @"packageId");
    if (![pid isKindOfClass:[NSString class]]) pid = LEValue(cell, @"packageId");
    return [pid isKindOfClass:[NSString class]] && [pid isEqualToString:kLEPid];
}

static void LEStartIconTimer(id tabBar);

static void LERefreshTabBarIcon(id tabBar) {
    @try {
        // Restart the repaint timer here, not only on first injection: the
        // panel is torn down when it closes, which invalidates the timer, and
        // LEInjectTab returns early the next time because the item already
        // exists. That is why the icon showed up and then vanished for good.
        LEStartIconTimer(tabBar);

        id collection = LEValue(tabBar, @"_collectionView");
        if (![collection isKindOfClass:[UICollectionView class]]) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:tabBar];
            while (stack.count && !collection) {
                UIView *view = stack.lastObject;
                [stack removeLastObject];
                if ([view isKindOfClass:[UICollectionView class]]) { collection = view; break; }
                [stack addObjectsFromArray:view.subviews];
            }
        }
        if (![collection isKindOfClass:[UICollectionView class]]) return;

        NSArray *items = LEValue(tabBar, @"_innerTabItems");
        NSInteger targetIndex = NSNotFound;
        if ([items isKindOfClass:[NSArray class]]) {
            for (NSInteger i = 0; i < (NSInteger)items.count; i++) {
                id pid = LEValue(items[i], @"packageId");
                if ([pid isKindOfClass:[NSString class]] && [pid isEqualToString:kLEPid]) {
                    targetIndex = i;
                    // The host may rewrite the item while rebuilding the bar.
                    // Put our bitmap back every tick — cheap, and it is what
                    // keeps the tab from ending up with an empty icon.
                    UIImage *itemIcon = LEIconImage(NO);
                    for (NSString *key in @[@"icon", @"image", @"iconImage",
                                            @"tabIcon", @"normalIcon"]) {
                        @try {
                            if (![LEValue(items[i], key) isKindOfClass:[UIImage class]]) {
                                [items[i] setValue:itemIcon forKey:key];
                            }
                        } @catch (__unused NSException *e) {}
                    }
                    break;
                }
            }
        }

        for (UICollectionViewCell *cell in [(UICollectionView *)collection visibleCells]) {
            NSIndexPath *indexPath = [(UICollectionView *)collection indexPathForCell:cell];
            if (!indexPath) continue;
            BOOL isLocal = (targetIndex != NSNotFound)
                ? (indexPath.item == targetIndex)
                : LECellIsLocalEmoji(cell);
            if (isLocal) {
                LEApplyIconToCell(cell);
            } else {
                // Cells are recycled: drop our overlay so a smiley never shows
                // up on a neighbouring tab.
                UIView *overlay = [cell viewWithTag:0x54474943];
                if (overlay) [overlay removeFromSuperview];
            }
        }
    } @catch (__unused NSException *e) {
        // Icon decoration must never crash the host.
    }
}

static void LEStartIconTimer(id tabBar) {
    // A reopened panel is a new bar instance. Keep tracking the live one;
    // otherwise the timer would be invalidated on the dead bar and the icon
    // would never come back (which is exactly the "shows up then disappears"
    // symptom).
    gLETabBar = tabBar;
    if (gLEIconTimer) return;
    gLEIconTimer = [NSTimer scheduledTimerWithTimeInterval:0.6
                                                   repeats:YES
                                                     block:^(NSTimer *timer) {
        id bar = gLETabBar;
        if (!bar || ![bar isKindOfClass:[UIView class]] || !((UIView *)bar).window) {
            [timer invalidate];
            if (gLEIconTimer == timer) gLEIconTimer = nil;
            gLETabBar = nil;
            return;
        }
        LERefreshTabBarIcon(bar);
    }];
    gLEIconTimer.tolerance = 0.3;
}

static void LEInjectTab(id tabBar) {
    NSMutableArray *items = nil;
    @try {
        items = LEValue(tabBar, @"_innerTabItems");
    } @catch (__unused NSException *e) {
        return;
    }
    if (![items isKindOfClass:[NSMutableArray class]]) return;

    for (id item in items) {
        id pid = LEValue(item, @"packageId");
        if ([pid isKindOfClass:[NSString class]] && [pid isEqualToString:kLEPid]) {
            // Already injected: the panel may have been rebuilt, so make sure
            // the repaint timer is alive instead of returning silently.
            LEStartIconTimer(tabBar);
            return;
        }
    }

    Class itemClass = NSClassFromString(@"EmoticonTabItem");
    if (!itemClass) return;

    id item = [[itemClass alloc] init];
    [item setValue:kLEPid forKey:@"packageId"];
    [item setValue:@3 forKey:@"type"];
    [item setValue:@"本地收藏" forKey:@"accessibilityName"];

    // Hand the host the real, pre-coloured 22pt bitmap. That is how the
    // original ZDY tab kept its icon forever: the icon lives in the item, and
    // the host redraws it on every reload/reuse. AlwaysOriginal means it can
    // never be re-tinted white.
    UIImage *itemIcon = LEIconImage(NO);
    for (NSString *key in @[@"icon", @"image", @"iconImage", @"tabIcon",
                            @"normalIcon", @"selectedIcon", @"iconName"]) {
        @try {
            if ([key isEqualToString:@"iconName"]) [item setValue:@"face.smiling" forKey:key];
            else [item setValue:itemIcon forKey:key];
        } @catch (__unused NSException *e) {}
    }

    // Writing every ivar whose name contained "icon" used to hit colours and
    // URLs too, which corrupted the tab item and left the icon blank. The
    // keys above cover the real fields; the overlay covers the rest.

    [items insertObject:item atIndex:MIN(items.count, 2)];
    LEStartIconTimer(tabBar);

    // The host's collection was laid out before the item existed, so ask for
    // a reload on the next runloop turn (never inside setInnerTabItems:).
    __weak id weakBar = tabBar;
    dispatch_async(dispatch_get_main_queue(), ^{
        id bar = weakBar;
        if (!bar) return;
        if ([bar respondsToSelector:@selector(reloadData)]) [bar performSelector:@selector(reloadData)];
        LERefreshTabBarIcon(bar);
    });

    for (NSNumber *delay in @[@0.1, @0.3, @0.6, @1.2, @2.4]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ LERefreshTabBarIcon(tabBar); });
    }
}

static void LEHookSetInnerTabItems(id self, SEL _cmd, id items) {
    if (gOrigSetInnerTabItems) gOrigSetInnerTabItems(self, _cmd, items);
    LEInjectTab(self);
}

static void LERefreshTabBarIcon(id tabBar);

static void LEHookLayoutSubviews(id self, SEL _cmd) {
    if (gOrigLayoutSubviews) gOrigLayoutSubviews(self, _cmd);
    static CFAbsoluteTime lastRefresh = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastRefresh < 0.35) return;
    lastRefresh = now;
    __weak id weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        id strongSelf = weakSelf;
        if (strongSelf) LERefreshTabBarIcon(strongSelf);
    });
}

static void LEHookReloadData(id self, SEL _cmd) {
    if (gOrigReloadData) gOrigReloadData(self, _cmd);
    LEInjectTab(self);
    __weak id weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        id strongSelf = weakSelf;
        if (strongSelf) LERefreshTabBarIcon(strongSelf);
    });
}

#pragma mark - Section / page

static id LECreateSectionInfo(void) {
    Class infoClass = NSClassFromString(@"EmoticonBoardCrossSectionInfo");
    Class wrapClass = NSClassFromString(@"EmoticonBoardPageWrap");
    if (!infoClass || !wrapClass) return nil;

    id wrap = [[wrapClass alloc] init];
    [wrap setValue:kLEPid forKey:@"_pid"];

    id info = [[infoClass alloc] init];
    [info setValue:wrap forKey:@"_pageWrap"];
    return info;
}

static id LEHookSectionInfoForPid(id self, SEL _cmd, id pid) {
    if ([pid isKindOfClass:[NSString class]] && [pid isEqualToString:kLEPid]) {
        NSArray *sections = LEValue(self, @"_sectionInfoArray");
        if ([sections isKindOfClass:[NSArray class]]) {
            for (id section in sections) {
                if (LEPidIsLocal(LEValue(section, @"_pageWrap"))) return section;
            }
        }
        return LECreateSectionInfo();
    }
    return gOrigSectionInfoForPid ? gOrigSectionInfoForPid(self, _cmd, pid) : nil;
}

static void LEEnsureSection(id controller) {
    NSMutableArray *sections = LEValue(controller, @"_sectionInfoArray");
    if (![sections isKindOfClass:[NSMutableArray class]]) return;

    for (id section in sections) {
        if (LEPidIsLocal(LEValue(section, @"_pageWrap"))) return;
    }

    NSInteger index = MIN((NSInteger)sections.count, 2);
    for (NSInteger i = 0; i < (NSInteger)sections.count; i++) {
        id pid = LEValue(LEValue(sections[i], @"_pageWrap"), @"_pid");
        if ([pid isKindOfClass:[NSString class]] && [pid isEqualToString:@"custom_emoticon_pid"]) {
            index = i + 1;
            break;
        }
    }

    id info = LECreateSectionInfo();
    if (!info) return;

    [sections insertObject:info atIndex:index];

    NSMutableDictionary *dict = LEValue(controller, @"_pidToSectionInfoDict");
    if ([dict isKindOfClass:[NSMutableDictionary class]]) {
        [dict setObject:info forKey:kLEPid];
    }

    for (NSInteger i = index; i < (NSInteger)sections.count; i++) {
        [sections[i] setValue:@(i) forKey:@"_sectionIndex"];
    }
    LEReloadCollection(controller);
}

static void LEHookSetPageArray(id self, SEL _cmd, id array) {
    if (gOrigSetPageArray) gOrigSetPageArray(self, _cmd, array);
    LEEnsureSection(self);
}

static void LEHookSetPageArrayShow(id self, SEL _cmd, id array, BOOL show) {
    if (gOrigSetPageArrayShow) gOrigSetPageArrayShow(self, _cmd, array, show);
    LEEnsureSection(self);
}

static id LEHookCellForItem(id self, SEL _cmd, id collectionView, id indexPath) {
    NSArray *sections = LEValue(self, @"_sectionInfoArray");
    NSInteger item = [[indexPath valueForKey:@"item"] integerValue];
    if ([sections isKindOfClass:[NSArray class]] && item >= 0 && item < (NSInteger)sections.count) {
        id wrap = LEValue(sections[item], @"_pageWrap");
        if (LEPidIsLocal(wrap)) {
            [collectionView registerClass:[LELocalEmojiPanelCell class]
                   forCellWithReuseIdentifier:@"LEBoardCell"];
            return [collectionView dequeueReusableCellWithReuseIdentifier:@"LEBoardCell"
                                                             forIndexPath:indexPath];
        }
    }
    return gOrigCellForItem ? gOrigCellForItem(self, _cmd, collectionView, indexPath) : nil;
}

static id LEHookPageViewForSection(id self, SEL _cmd, id sectionInfo) {
    if (LEPidIsLocal(self)) {
        return [[LELocalEmojiPageView alloc] init];
    }
    return gOrigPageViewForSection ? gOrigPageViewForSection(self, _cmd, sectionInfo) : nil;
}

#pragma mark - Install

static void LEHookMethod(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls || !sel) return;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    if (original) *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
}

@implementation LEBoardHook

+ (void)rescan {
    static Class tabBarClass = Nil;
    static Class controllerClass = Nil;
    static BOOL looked = NO;
    static __weak UIView *lastTabBar = nil;
    static __weak id lastController = nil;
    static BOOL everFound = NO;
    static NSInteger tick = 0;
    if (!looked) {
        looked = YES;
        tabBarClass = LEFindClass(@[@"EmoticonBoardDynamicTabBar", @"EmoticonBoardTabBar"]);
        controllerClass = LEFindClass(@[@"EmoticonBoardCrossCollectionController",
                                         @"EmoticonBoardCollectionController"]);
    }
    if (!tabBarClass) return;

    tick++;
    UIView *known = lastTabBar;
    if (known && known.window) {
        NSArray *items = LEValue(known, @"_innerTabItems");
        BOOL present = NO;
        if ([items isKindOfClass:[NSArray class]]) {
            for (id item in items) {
                id pid = LEValue(item, @"packageId");
                if ([pid isKindOfClass:[NSString class]] && [pid isEqualToString:kLEPid]) {
                    present = YES;
                    break;
                }
            }
        }
        if (present) {
            // Cheap path: just keep the icon painted. A full window walk every
            // tick would cost more than the panel is worth.
            if (tick % 4 == 0) {
                LERefreshTabBarIcon(known);
                id controller = lastController;
                if (controller) LEEnsureSection(controller);
            }
            return;
        }
    } else if (known || everFound) {
        // Panel is closed (or its bar was torn down). A full window walk every
        // tick would burn CPU in the host; four ticks (~6s) is plenty to
        // notice a reopened panel.
        if (tick % 4 != 0) return;
    }

    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.hidden || window.alpha < 0.01) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
        NSInteger guard = 0;
        while (stack.count && guard++ < 4000) {
            UIView *view = stack.lastObject;
            [stack removeLastObject];
            if ([view isKindOfClass:tabBarClass]) {
                LEInjectTab(view);
                lastTabBar = view;
                everFound = YES;
                continue;
            }
            if ([view isKindOfClass:controllerClass]) {
                LEEnsureSection(view);
                lastController = view;
            }
            [stack addObjectsFromArray:view.subviews];
        }
    }
}

+ (void)install {
    static BOOL installed = NO;
    if (installed) return;

    Class tabBar = LEFindClass(@[@"EmoticonBoardDynamicTabBar", @"EmoticonBoardTabBar"]);
    Class controller = LEFindClass(@[@"EmoticonBoardCrossCollectionController",
                                      @"EmoticonBoardCollectionController"]);
    Class pageWrap = LEFindClass(@[@"EmoticonBoardPageWrap",
                                   @"EmoticonBoardPageInfo"]);

    if (!tabBar || !controller) {
        return;
    }
    installed = YES;

    LEHookMethod(tabBar, NSSelectorFromString(@"setInnerTabItems:"),
                 (IMP)LEHookSetInnerTabItems, (IMP *)&gOrigSetInnerTabItems);
    LEHookMethod(tabBar, NSSelectorFromString(@"reloadData"),
                 (IMP)LEHookReloadData, (IMP *)&gOrigReloadData);
    LEHookMethod(tabBar, NSSelectorFromString(@"layoutSubviews"),
                 (IMP)LEHookLayoutSubviews, (IMP *)&gOrigLayoutSubviews);

    LEHookMethod(controller, NSSelectorFromString(@"sectionInfoForPid:"),
                 (IMP)LEHookSectionInfoForPid, (IMP *)&gOrigSectionInfoForPid);
    LEHookMethod(controller, NSSelectorFromString(@"setEmoticonPageArray:"),
                 (IMP)LEHookSetPageArray, (IMP *)&gOrigSetPageArray);
    LEHookMethod(controller, NSSelectorFromString(@"setEmoticonPageArray:show:"),
                 (IMP)LEHookSetPageArrayShow, (IMP *)&gOrigSetPageArrayShow);
    LEHookMethod(controller, NSSelectorFromString(@"collectionView:cellForItemAtIndexPath:"),
                 (IMP)LEHookCellForItem, (IMP *)&gOrigCellForItem);

    LEHookMethod(pageWrap, NSSelectorFromString(@"pageViewForSectionInfo:"),
                 (IMP)LEHookPageViewForSection, (IMP *)&gOrigPageViewForSection);

    LEInstallFavoriteHooks();

}

@end
