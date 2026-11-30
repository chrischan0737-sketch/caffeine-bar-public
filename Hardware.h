#import <Cocoa/Cocoa.h>

typedef struct {
    uint64_t available;
    uint64_t total;
} StartupDiskCapacity;

StartupDiskCapacity ReadStartupDiskCapacity(void);

@interface HardwareDetailsView : NSView
- (instancetype)initWithFrame:(NSRect)frame backTarget:(id)target action:(SEL)action;
- (void)refresh;
- (void)cancelRefresh;
@end
