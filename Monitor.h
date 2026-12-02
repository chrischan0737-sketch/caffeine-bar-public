#import <Cocoa/Cocoa.h>

int WriteRankingIcons(NSArray<NSString *> *paths);

@interface Monitor : NSObject
- (instancetype)initWithFrame:(NSRect)frame inView:(NSView *)parent;
- (void)start;
- (void)pause;
- (void)restartAfterWake;
- (void)stop;
@end

@interface PanelSegmentedControl : NSSegmentedControl
@property NSInteger reselectableSegment;
@property(nonatomic) BOOL showsReselectablePreview;
- (instancetype)initWithFrame:(NSRect)frame labels:(NSArray<NSString *> *)labels target:(id)target action:(SEL)action;
@end
