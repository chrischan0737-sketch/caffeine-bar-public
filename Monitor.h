#import <Cocoa/Cocoa.h>

@interface Monitor : NSObject
- (instancetype)initWithFrame:(NSRect)frame inView:(NSView *)parent;
- (void)start;
- (void)stop;
@end

@interface PanelSegmentedControl : NSSegmentedControl
- (instancetype)initWithFrame:(NSRect)frame labels:(NSArray<NSString *> *)labels target:(id)target action:(SEL)action;
@end
