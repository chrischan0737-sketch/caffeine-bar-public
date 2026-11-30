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

@interface QuitMenuButton : NSButton
@property NSImageView *glyph;
@property NSTextField *caption;
@property NSTrackingArea *hoverArea;
@property BOOL hovered;
@end

@implementation QuitMenuButton
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.bordered = NO;
    self.title = @"";
    self.focusRingType = NSFocusRingTypeExterior;
    [self setAccessibilityLabel:@"退出咖啡因"];

    self.glyph = [[NSImageView alloc] initWithFrame:NSMakeRect(15,6,16,16)];
    NSImage *image = [NSImage imageWithSystemSymbolName:@"rectangle.portrait.and.arrow.right" accessibilityDescription:nil];
    image.template = YES;
    self.glyph.image = image;
    [self.glyph setAccessibilityElement:NO];
    [self addSubview:self.glyph];

    self.caption = [NSTextField labelWithString:@"退出咖啡因"];
    self.caption.frame = NSMakeRect(39,4,NSWidth(frame)-49,20);
    self.caption.font = [NSFont systemFontOfSize:13];
    [self.caption setAccessibilityElement:NO];
    [self addSubview:self.caption];
    [self updateHover:NO];
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (NSView *)hitTest:(NSPoint)point { return [super hitTest:point] ? self : nil; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea) [self removeTrackingArea:self.hoverArea];
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:self.hoverArea];
    NSPoint pointer = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
    [self updateHover:self.window.visible && NSPointInRect(pointer,self.bounds)];
}
- (void)mouseEntered:(NSEvent *)event { [self updateHover:YES]; }
- (void)mouseExited:(NSEvent *)event { [self updateHover:NO]; }
- (void)updateHover:(BOOL)hovered {
    self.hovered = hovered;
    NSColor *foreground = hovered ? NSColor.selectedMenuItemTextColor : NSColor.labelColor;
    self.glyph.contentTintColor = foreground;
    self.caption.textColor = foreground;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    if (self.hovered) {
        [NSColor.selectedContentBackgroundColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:8 yRadius:8] fill];
    }
}
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask {
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:8 yRadius:8] fill];
}
@end

@interface AppearanceButton : NSButton
@property NSView<GlassSurface> *glassBackdrop;
@property NSTrackingArea *hoverArea;
@property(nonatomic) BOOL menuTracking;
@property(nonatomic) BOOL hovered;
@end

@implementation AppearanceButton
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    NSImage *sun = [NSImage imageWithSystemSymbolName:@"sun.max" accessibilityDescription:nil];
    self.image = [sun imageWithSymbolConfiguration:
        [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightRegular]];
    self.image.template = YES;
    self.title = @"";
    self.imagePosition = NSImageOnly;
    self.imageScaling = NSImageScaleNone;
    self.bordered = NO;
    self.focusRingType = NSFocusRingTypeExterior;
    self.toolTip = @"外观";
    [self setAccessibilityLabel:@"外观"];

    NSRect glassFrame = NSInsetRect(frame,1,1);
    self.glassBackdrop = [[NSClassFromString(@"NSGlassEffectView") alloc] initWithFrame:glassFrame];
    self.glassBackdrop.cornerRadius = NSWidth(glassFrame) / 2;
    self.glassBackdrop.contentView = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint,glassFrame.size}];
    [self.glassBackdrop setAccessibilityElement:NO];
    [self updateVisualState];
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea) [self removeTrackingArea:self.hoverArea];
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:self.hoverArea];
    [self syncPointer];
}
- (void)syncPointer {
    NSPoint pointer = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
    self.hovered = self.window.visible && NSPointInRect(pointer,self.bounds);
    [self updateVisualState];
}
- (void)mouseEntered:(NSEvent *)event {
    self.hovered = YES;
    [self updateVisualState];
}
- (void)mouseExited:(NSEvent *)event {
    self.hovered = NO;
    [self updateVisualState];
}
- (void)setMenuTracking:(BOOL)menuTracking {
    _menuTracking = menuTracking;
    [self syncPointer];
}
- (void)highlight:(BOOL)flag {
    [super highlight:flag];
    [self updateVisualState];
}
- (void)updateVisualState {
    BOOL pressed = self.cell.highlighted;
    BOOL highlighted = self.hovered || self.menuTracking || pressed;
    self.glassBackdrop.hidden = !highlighted;
    self.glassBackdrop.alphaValue = pressed ? 0.78 : 1;
    self.contentTintColor = highlighted ? NSColor.labelColor : NSColor.secondaryLabelColor;
}
- (NSRect)focusRingMaskBounds { return NSInsetRect(self.bounds,1,1); }
- (void)drawFocusRingMask {
    [[NSBezierPath bezierPathWithOvalInRect:self.focusRingMaskBounds] fill];
}
@end

typedef NS_ENUM(NSInteger, PanelAppearance) {
    PanelAppearanceSystem,
    PanelAppearanceLight,
    PanelAppearanceDark
};

static NSString *const panelAppearanceKey = @"panelAppearance";

@interface CaffeineBar : NSObject <NSApplicationDelegate>
@property(strong) NSStatusItem *item;
@property(strong) Monitor *monitor;
@property(strong) GlassPanel *panel;
@property(strong) id outsideClick;
@property(strong) NSImageView *symbol;
@property(strong) NSTextField *heading;
@property(strong) NSSwitch *power;
@property(nonatomic) BOOL appearanceMenuOpen;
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
    self.item.button.action = @selector(show:);
    [self.item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    NSSize size = NSMakeSize(430, 420);
    NSView<GlassSurface> *glass = [[NSClassFromString(@"NSGlassEffectView") alloc] initWithFrame:(NSRect){NSZeroPoint,size}];
    NSView *body = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint,size}];
    // Let the native window frame clip the full-bleed glass to its own corners.
    glass.cornerRadius = 0;
    glass.contentView = body;
    self.symbol = [[NSImageView alloc] initWithFrame:NSMakeRect(20,359,34,42)];
    self.symbol.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:25 weight:NSFontWeightRegular];
    [body addSubview:self.symbol];
    self.heading = [NSTextField labelWithString:@""];
    self.heading.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    self.heading.frame = NSMakeRect(64,379,244,24);
    [body addSubview:self.heading];
    AppearanceButton *appearance = [[AppearanceButton alloc] initWithFrame:NSMakeRect(326,376,28,28)];
    appearance.target = self;
    appearance.action = @selector(showAppearanceMenu:);
    [body addSubview:appearance.glassBackdrop];
    [body addSubview:appearance];
    self.power = [[NSSwitch alloc] initWithFrame:NSMakeRect(364,376,46,28)];
    self.power.target = self;
    self.power.action = @selector(toggle:);
    [self.power setAccessibilityLabel:@"保持 Mac 唤醒"];
    [body addSubview:self.power];
    self.detail = [NSTextField labelWithString:@""];
    self.detail.textColor = NSColor.labelColor;
    self.detail.font = [NSFont systemFontOfSize:12];
    self.detail.frame = NSMakeRect(64,358,346,18);
    [body addSubview:self.detail];
    self.duration = [[PanelSegmentedControl alloc] initWithFrame:NSMakeRect(261,315,149,30)
        labels:@[@"6 小时", @"8 小时"] target:self action:@selector(choose:)];
    NSTextField *label = [NSTextField labelWithString:@"持续时长"];
    label.frame = NSMakeRect(20,322,122,19);
    [body addSubview:label];
    [self.duration setAccessibilityLabel:@"保持唤醒时长"];
    self.duration.selectedSegment = [NSUserDefaults.standardUserDefaults integerForKey:@"hours"] == 8 ? 1 : 0;
    [body addSubview:self.duration];
    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(20,305,390,1)];
    separator.boxType = NSBoxSeparator;
    [body addSubview:separator];
    self.monitor = [[Monitor alloc] initWithFrame:NSMakeRect(20,51,390,245) inView:body];
    QuitMenuButton *quit = [[QuitMenuButton alloc] initWithFrame:NSMakeRect(5,7,size.width-10,28)];
    quit.target = NSApp;
    quit.action = @selector(terminate:);
    NSBox *footerRule = [[NSBox alloc] initWithFrame:NSMakeRect(20,40,390,1)];
    footerRule.boxType = NSBoxSeparator;
    [body addSubview:footerRule];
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
    [self applyAppearance];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(panelLostFocus:) name:NSWindowDidResignKeyNotification object:self.panel];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(frontAppChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    __weak CaffeineBar *weakSelf = self;
    self.panel.didOrderOut = ^{ [weakSelf.monitor stop]; };
    self.outsideClick = [NSEvent addGlobalMonitorForEventsMatchingMask:
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown
        handler:^(NSEvent *event){
            if (!weakSelf.appearanceMenuOpen && ![weakSelf mouseOverStatusButton]) [weakSelf.panel orderOut:nil];
        }];
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event){
        if (weakSelf.panel.visible && !weakSelf.appearanceMenuOpen && event.keyCode == 53) {
            [weakSelf.panel orderOut:nil];
            return nil;
        }
        return event;
    }];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(woke:) name:NSSystemClockDidChangeNotification object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(systemWoke:) name:NSWorkspaceDidWakeNotification object:nil];
    [self refresh];
}
- (PanelAppearance)appearancePreference {
    NSInteger preference = [NSUserDefaults.standardUserDefaults integerForKey:panelAppearanceKey];
    return preference == PanelAppearanceLight || preference == PanelAppearanceDark ? preference : PanelAppearanceSystem;
}
- (void)applyAppearance {
    NSAppearanceName name = nil;
    switch (self.appearancePreference) {
        case PanelAppearanceLight: name = NSAppearanceNameAqua; break;
        case PanelAppearanceDark: name = NSAppearanceNameDarkAqua; break;
        case PanelAppearanceSystem: break;
    }
    self.panel.appearance = name ? [NSAppearance appearanceNamed:name] : nil;
}
- (void)showAppearanceMenu:(AppearanceButton *)sender {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"外观"];
    menu.appearance = self.panel.effectiveAppearance;
    menu.showsStateColumn = YES;
    PanelAppearance current = self.appearancePreference;
    NSArray<NSString *> *titles = @[@"跟随系统", @"浅色", @"深色"];
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:titles[i] action:@selector(chooseAppearance:) keyEquivalent:@""];
        item.target = self;
        item.tag = i;
        item.state = i == current ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:item];
    }
    // Native menu tracking can temporarily take focus from the nonactivating panel.
    BOOL restoreKey = self.panel.keyWindow;
    self.appearanceMenuOpen = YES;
    sender.menuTracking = YES;
    CGFloat y = sender.flipped ? NSMaxY(sender.bounds) + 4 : NSMinY(sender.bounds) - 4;
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(sender.bounds),y) inView:sender];
    if (restoreKey && self.panel.visible && !self.panel.keyWindow) [self.panel makeKeyWindow];
    self.appearanceMenuOpen = NO;
    sender.menuTracking = NO;
}
- (void)chooseAppearance:(NSMenuItem *)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (sender.tag == PanelAppearanceSystem) [defaults removeObjectForKey:panelAppearanceKey];
    else [defaults setInteger:sender.tag forKey:panelAppearanceKey];
    [self applyAppearance];
}
- (BOOL)mouseOverStatusButton {
    NSStatusBarButton *button = self.item.button;
    NSWindow *window = button.window;
    if (!window.visible || button.hiddenOrHasHiddenAncestor) return NO;
    NSRect bounds = [window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
    return NSPointInRect(NSEvent.mouseLocation, bounds);
}
- (void)panelLostFocus:(NSNotification *)note {
    if (self.appearanceMenuOpen) return;
    NSEventType type = NSApp.currentEvent.type;
    BOOL mouseClick = NSEvent.pressedMouseButtons || type == NSEventTypeLeftMouseUp || type == NSEventTypeRightMouseUp;
    if (!mouseClick || ![self mouseOverStatusButton]) [self.panel orderOut:nil];
}
- (void)frontAppChanged:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!self.appearanceMenuOpen && self.panel.visible && app && app.processIdentifier != NSProcessInfo.processInfo.processIdentifier) {
        [self.panel orderOut:nil];
    }
}
- (NSInteger)hours {
    return self.duration.selectedSegment == 1 ? 8 : 6;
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
        if (!self.panel.visible) [self show:nil];
        NSString *failure = @"设置失败，请再试一次";
        self.power.toolTip = failure;
        NSAccessibilityPostNotificationWithUserInfo(self.power, NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey:failure, NSAccessibilityPriorityKey:@(NSAccessibilityPriorityHigh)});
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
    self.power.toolTip = @"防止 Mac 因空闲而睡眠";
    self.heading.stringValue = on ? @"正在保持唤醒" : @"防睡眠已关闭";
    NSString *status = @"已关闭";
    if (on) {
        NSDateFormatter *format = [NSDateFormatter new];
        format.dateFormat = @"HH:mm";
        NSInteger minutes = MAX(1, (NSInteger)ceil((self.end - continuousSeconds()) / 60));
        NSString *left = minutes >= 60 ? [NSString stringWithFormat:@"%ld 小时 %ld 分",minutes / 60,minutes % 60] : [NSString stringWithFormat:@"%ld 分",minutes];
        status = [NSString stringWithFormat:@"剩余 %@ · %@ 结束",left,[format stringFromDate:[NSDate dateWithTimeIntervalSinceNow:self.end - continuousSeconds()]]];
    }
    self.detail.stringValue = on ? status : @"Mac 按系统设置睡眠";
    NSImage *image = [NSImage imageWithSystemSymbolName:on ? @"cup.and.saucer.fill" : @"cup.and.saucer" accessibilityDescription:@"咖啡因"];
    image.template = YES;
    self.symbol.image = image;
    self.symbol.contentTintColor = on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    self.item.button.image = image;
    self.item.button.toolTip = [NSString stringWithFormat:@"%@\n单击打开面板", status];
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
