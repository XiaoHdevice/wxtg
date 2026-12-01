#import <Foundation/Foundation.h>

@interface LEBoardHook : NSObject
+ (void)install;
/// Re-inserts the tab if the host dropped it (it rebuilds _innerTabItems on
/// every panel open). Safe to call often.
+ (void)rescan;
@end
