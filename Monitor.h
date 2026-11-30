#import <Cocoa/Cocoa.h>

@interface Monitor : NSObject
- (instancetype)initWithFrame:(NSRect)frame inView:(NSView *)parent;
- (void)start;
- (void)stop;
@end
