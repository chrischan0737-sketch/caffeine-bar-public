#import "Monitor.h"
#import <IOKit/pwr_mgt/IOPMLib.h>

// The public AppKit class ships with macOS 26. Resolve it on this Mac's older SDK.
@protocol GlassSurface
@property(strong) NSView *contentView;
@property CGFloat cornerRadius;
@end

static NSTimeInterval continuousSeconds(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
}

static NSPoint panelOrigin(NSSize size, NSRect visible, NSRect anchor) {
    CGFloat right = NSMaxX(visible) - size.width - 4;
    CGFloat top = NSMaxY(visible) - 4;
    CGFloat x = NSIsEmptyRect(anchor) ? right : NSMidX(anchor) - size.width / 2;
    CGFloat y = NSIsEmptyRect(anchor) ? top : NSMinY(anchor) - 4;
    return NSMakePoint(round(MAX(NSMinX(visible) + 4, MIN(x, right))),
                       round(MIN(top, MAX(y, NSMinY(visible) + size.height + 4))));
}

@interface GlassPanel : NSPanel
@property(copy) void (^didOrderOut)(void);
@end
@implementation GlassPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)orderOut:(id)sender {
    [super orderOut:sender];
    if (self.didOrderOut) self.didOrderOut();
}
@end

@interface CaffeineBar : NSObject <NSApplicationDelegate>
@property(strong) NSStatusItem *item;
@property(strong) Monitor *monitor;
@property(strong) GlassPanel *panel;
@property(strong) id outsideClick;
@property(strong) NSImageView *symbol;
@property(strong) NSTextField *heading;
@property(strong) NSSwitch *power;
@property(strong) NSSegmentedControl *duration;
@property(strong) NSTextField *detail;
@property NSTimeInterval start;
@property NSTimeInterval end;
@property(strong) NSTimer *timer;
@property IOPMAssertionID assertion;
@end

@implementation CaffeineBar
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    self.item.button.target = self;
    self.item.button.action = @selector(statusClick:);
    [self.item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    NSSize size = NSMakeSize(410, 405);
    NSView<GlassSurface> *glass = [[NSClassFromString(@"NSGlassEffectView") alloc] initWithFrame:(NSRect){NSZeroPoint,size}];
    NSView *body = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint,size}];
    // Let the native window frame clip the full-bleed glass to its own corners.
    glass.cornerRadius = 0;
    glass.contentView = body;
    self.symbol = [[NSImageView alloc] initWithFrame:NSMakeRect(18,345,34,42)];
    self.symbol.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:25 weight:NSFontWeightRegular];
    [body addSubview:self.symbol];
    self.heading = [NSTextField labelWithString:@""];
    self.heading.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    self.heading.frame = NSMakeRect(62,364,265,23);
    [body addSubview:self.heading];
    self.power = [[NSSwitch alloc] initWithFrame:NSMakeRect(351,362,39,25)];
    self.power.target = self;
    self.power.action = @selector(toggle:);
    [self.power setAccessibilityLabel:@"保持 Mac 唤醒"];
    [body addSubview:self.power];
    self.detail = [NSTextField labelWithString:@""];
    self.detail.textColor = NSColor.secondaryLabelColor;
    self.detail.font = [NSFont systemFontOfSize:12];
    self.detail.frame = NSMakeRect(62,343,328,18);
    [body addSubview:self.detail];
    self.duration = [NSSegmentedControl segmentedControlWithLabels:@[@"6 小时",@"8 小时"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(choose:)];
    NSTextField *label = [NSTextField labelWithString:@"保持唤醒时长"];
    label.frame = NSMakeRect(18,308,102,19);
    [body addSubview:label];
    [self.duration setAccessibilityLabel:@"保持唤醒时长"];
    self.duration.frame = NSMakeRect(241,301,149,30);
    self.duration.segmentDistribution = NSSegmentDistributionFillEqually;
    self.duration.selectedSegment = [NSUserDefaults.standardUserDefaults integerForKey:@"hours"] == 8 ? 1 : 0;
    [body addSubview:self.duration];
    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(18,291,372,1)];
    separator.boxType = NSBoxSeparator;
    [body addSubview:separator];
    self.monitor = [[Monitor alloc] initWithFrame:NSMakeRect(18,37,374,244) inView:body];
    NSButton *quit = [NSButton buttonWithTitle:@"退出咖啡因" target:NSApp action:@selector(terminate:)];
    quit.bordered = NO;
    quit.font = [NSFont systemFontOfSize:12];
    [quit sizeToFit];
    [quit setFrameOrigin:NSMakePoint(18,12)];
    [body addSubview:quit];
    self.panel = [[GlassPanel alloc] initWithContentRect:(NSRect){NSZeroPoint,size}
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskFullSizeContentView | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    self.panel.opaque = NO;
    self.panel.backgroundColor = NSColor.clearColor;
    self.panel.titleVisibility = NSWindowTitleHidden;
    self.panel.titlebarAppearsTransparent = YES;
    self.panel.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    self.panel.movable = NO;
    for (NSInteger kind = NSWindowCloseButton; kind <= NSWindowZoomButton; kind++) {
        [self.panel standardWindowButton:kind].hidden = YES;
    }
    self.panel.hasShadow = YES;
    self.panel.level = NSPopUpMenuWindowLevel;
    self.panel.hidesOnDeactivate = NO;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.panel.contentView = glass;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(panelLostFocus:) name:NSWindowDidResignKeyNotification object:self.panel];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(frontAppChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    __weak CaffeineBar *weakSelf = self;
    self.panel.didOrderOut = ^{ [weakSelf.monitor stop]; };
    self.outsideClick = [NSEvent addGlobalMonitorForEventsMatchingMask:
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown
        handler:^(NSEvent *event){ [weakSelf.panel orderOut:nil]; }];
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event){
        if (weakSelf.panel.visible && event.keyCode == 53) {
            [weakSelf.panel orderOut:nil];
            return nil;
        }
        return event;
    }];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(woke:) name:NSSystemClockDidChangeNotification object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(systemWoke:) name:NSWorkspaceDidWakeNotification object:nil];
    [self refresh];
}
- (void)panelLostFocus:(NSNotification *)note {
    [self.panel orderOut:nil];
}
- (void)frontAppChanged:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (self.panel.visible && app && app.processIdentifier != NSProcessInfo.processInfo.processIdentifier) {
        [self.panel orderOut:nil];
    }
}
- (NSInteger)hours {
    return self.duration.selectedSegment == 1 ? 8 : 6;
}
- (void)statusClick:(id)sender {
    NSEvent *event = NSApp.currentEvent;
    if (event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl)) {
        [self show:sender];
    } else {
        [self.panel orderOut:nil];
        [self toggle:sender];
    }
}
- (void)choose:(id)sender {
    if (self.assertion && self.end <= continuousSeconds()) [self stop];
    if (self.assertion && ![self applyFrom:self.start]) {
        self.duration.selectedSegment = [NSUserDefaults.standardUserDefaults integerForKey:@"hours"] == 8 ? 1 : 0;
        return;
    }
    [NSUserDefaults.standardUserDefaults setInteger:self.hours forKey:@"hours"];
    [self refresh];
}
- (BOOL)applyFrom:(NSTimeInterval)start {
    NSTimeInterval deadline = start + self.hours * 3600;
    NSTimeInterval remaining = deadline - continuousSeconds();
    if (remaining <= 0) {
        [self stop];
        return YES;
    }
    IOPMAssertionID replacement = 0;
    IOReturn result = IOPMAssertionCreateWithDescription(kIOPMAssertionTypePreventUserIdleSystemSleep, CFSTR("CaffeineBar"), NULL, NULL, NULL, remaining, kIOPMAssertionTimeoutActionRelease, &replacement);
    if (result != kIOReturnSuccess) {
        [self refresh];
        self.detail.stringValue = @"设置失败，请再试一次";
        if (!self.panel.visible) [self show:nil];
        return NO;
    }
    if (self.assertion) IOPMAssertionRelease(self.assertion);
    self.assertion = replacement;
    self.start = start;
    self.end = deadline;
    [self tick];
    return YES;
}
- (void)tick {
    [self.timer invalidate];
    NSTimeInterval remaining = (self.end - continuousSeconds());
    if (remaining <= 0) {
        [self stop];
        return;
    }
    [self refresh];
    NSTimeInterval next = remaining - (ceil(remaining / 60.0) - 1) * 60;
    self.timer = [NSTimer timerWithTimeInterval:MAX(0.05,next) repeats:NO block:^(NSTimer *timer){ [self tick]; }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)stop {
    [self.timer invalidate];
    self.timer = nil;
    if (self.assertion) IOPMAssertionRelease(self.assertion);
    self.assertion = 0;
    self.start = 0;
    self.end = 0;
    [self refresh];
}
- (void)toggle:(id)sender {
    NSTimeInterval now = continuousSeconds();
    if (self.assertion && self.end > now) [self stop];
    else {
        if (self.assertion) [self stop];
        [self applyFrom:now];
    }
}
- (void)refresh {
    BOOL on = self.assertion != 0;
    self.power.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    self.heading.stringValue = on ? @"正在保持唤醒" : @"咖啡因已关闭";
    NSString *status = @"已关闭";
    if (on) {
        NSDateFormatter *format = [NSDateFormatter new];
        format.dateFormat = @"HH:mm";
        NSInteger minutes = MAX(1, (NSInteger)ceil((self.end - continuousSeconds()) / 60));
        NSString *left = minutes >= 60 ? [NSString stringWithFormat:@"%ld 小时 %ld 分",minutes / 60,minutes % 60] : [NSString stringWithFormat:@"%ld 分",minutes];
        status = [NSString stringWithFormat:@"剩余 %@ · %@ 结束",left,[format stringFromDate:[NSDate dateWithTimeIntervalSinceNow:self.end - continuousSeconds()]]];
    }
    self.detail.stringValue = on ? status : [NSString stringWithFormat:@"开启后保持唤醒 %ld 小时", self.hours];
    NSImage *image = [NSImage imageWithSystemSymbolName:on ? @"cup.and.saucer.fill" : @"cup.and.saucer" accessibilityDescription:@"咖啡因"];
    image.template = YES;
    self.symbol.image = image;
    self.symbol.contentTintColor = on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    self.item.button.image = image;
    self.item.button.toolTip = [NSString stringWithFormat:@"%@\n单击%@ · 右键打开面板",status,on ? @"关闭" : @"开启"];
}
- (void)woke:(NSNotification *)note {
    if (self.end) [self tick];
}
- (void)systemWoke:(NSNotification *)note {
    [self woke:note];
    if (self.panel.visible) {
        [self.monitor stop];
        [self.monitor start];
    }
}
- (void)show:(id)sender {
    [self woke:nil];
    if (self.panel.visible) {
        [self.panel orderOut:sender];
        return;
    }
    NSStatusBarButton *button = self.item.button;
    NSWindow *window = button.window;
    NSScreen *screen = window.screen;
    NSRect anchor = NSZeroRect;
    if (self.item.visible && window.visible && screen && !button.hiddenOrHasHiddenAncestor) {
        NSRect rect = [window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
        if (NSContainsRect(screen.frame, rect) && !NSIsEmptyRect(rect)) anchor = rect;
    }
    if (NSIsEmptyRect(anchor)) {
        screen = NSScreen.mainScreen;
        for (NSScreen *candidate in NSScreen.screens) {
            if (NSMouseInRect(NSEvent.mouseLocation, candidate.frame, NO)) {
                screen = candidate;
                break;
            }
        }
    }
    if (!screen) return;
    [self.panel setFrameTopLeftPoint:panelOrigin(self.panel.frame.size, screen.visibleFrame, anchor)];
    [self.panel makeKeyAndOrderFront:nil];
    if (self.panel.visible) [self.monitor start];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)visible {
    if (!self.panel.visible) [self show:nil];
    return YES;
}
- (void)applicationWillTerminate:(NSNotification *)note { [self stop]; }
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) CaffeineBar *delegate = [CaffeineBar new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
