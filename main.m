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

static NSTimeInterval deadlineAssertionTimeout(NSTimeInterval remaining) {
    // powerd may round its timeout down. The app releases at the wall-clock deadline.
    return ceil(remaining) + 2;
}

static NSDate *tomorrowAtNine(NSDate *now) {
    NSCalendar *calendar = NSCalendar.autoupdatingCurrentCalendar;
    NSDate *tomorrow = [calendar dateByAddingUnit:NSCalendarUnitDay value:1 toDate:now options:0];
    return [calendar dateBySettingHour:9 minute:0 second:0 ofDate:tomorrow options:0];
}

static NSString *localDeadlineDescription(NSDate *deadline, NSDate *now) {
    NSCalendar *calendar = NSCalendar.autoupdatingCurrentCalendar;
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.calendar = calendar;
    formatter.timeZone = calendar.timeZone;
    NSDate *tomorrow = [calendar dateByAddingUnit:NSCalendarUnitDay value:1 toDate:now options:0];
    if ([calendar isDate:deadline inSameDayAsDate:now] || [calendar isDate:deadline inSameDayAsDate:tomorrow]) {
        NSString *day = [calendar isDate:deadline inSameDayAsDate:now] ? @"今天" : @"明天";
        formatter.dateFormat = @"HH:mm";
        return [NSString stringWithFormat:@"%@ %@", day, [formatter stringFromDate:deadline]];
    }
    formatter.dateFormat = [calendar component:NSCalendarUnitYear fromDate:deadline] ==
        [calendar component:NSCalendarUnitYear fromDate:now] ? @"M月d日 HH:mm" : @"yyyy年M月d日 HH:mm";
    return [formatter stringFromDate:deadline];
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

@interface DeadlineDayButton : NSButton
@property NSDate *date;
@property BOOL selectedDay;
@property BOOL otherMonth;
@property BOOL today;
@property(copy) void (^moveSelection)(NSInteger offset);
@end

@implementation DeadlineDayButton
- (BOOL)acceptsFirstResponder { return self.selectedDay; }
- (void)keyDown:(NSEvent *)event {
    switch (event.keyCode) {
        case 123: self.moveSelection(-1); return;
        case 124: self.moveSelection(1); return;
        case 125: self.moveSelection(7); return;
        case 126: self.moveSelection(-7); return;
        default: [super keyDown:event];
    }
}
- (void)drawRect:(NSRect)dirtyRect {
    NSColor *color = self.otherMonth ? NSColor.tertiaryLabelColor : NSColor.labelColor;
    if (self.today && !self.selectedDay) color = NSColor.controlAccentColor;
    if (self.selectedDay || self.cell.highlighted) {
        NSColor *fill = self.selectedDay ? NSColor.selectedContentBackgroundColor :
            [NSColor.labelColor colorWithAlphaComponent:0.12];
        [fill setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,1,1) xRadius:6 yRadius:6] fill];
        if (self.selectedDay) color = NSColor.alternateSelectedControlTextColor;
    }
    NSDictionary *style = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13
            weight:self.selectedDay || self.today ? NSFontWeightSemibold : NSFontWeightRegular],
        NSForegroundColorAttributeName: color
    };
    NSSize size = [self.title sizeWithAttributes:style];
    [self.title drawAtPoint:NSMakePoint(round(NSMidX(self.bounds) - size.width / 2),
        round(NSMidY(self.bounds) - size.height / 2)) withAttributes:style];
}
- (NSRect)focusRingMaskBounds { return NSInsetRect(self.bounds,1,1); }
- (void)drawFocusRingMask {
    [[NSBezierPath bezierPathWithRoundedRect:self.focusRingMaskBounds xRadius:6 yRadius:6] fill];
}
@end

@interface DeadlineCalendar : NSView
@property(nonatomic) NSDate *dateValue;
@property NSDate *visibleMonth;
@property NSTextField *monthHeading;
@property NSArray<NSTextField *> *weekdays;
@property NSArray<DeadlineDayButton *> *days;
@property(copy) void (^selectionChanged)(void);
- (void)focusSelectionWithRing:(BOOL)showRing;
@end

@implementation DeadlineCalendar
- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    CGFloat width = NSWidth(frame), height = NSHeight(frame), column = width / 7;
    self.monthHeading = [NSTextField labelWithString:@""];
    self.monthHeading.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    self.monthHeading.frame = NSMakeRect(0,height-23,width-58,21);
    [self addSubview:self.monthHeading];
    for (NSInteger direction = -1; direction <= 1; direction += 2) {
        NSString *symbol = direction < 0 ? @"chevron.left" : @"chevron.right";
        NSString *caption = direction < 0 ? @"上个月" : @"下个月";
        NSImage *image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:caption];
        NSButton *button = [NSButton buttonWithImage:image target:self action:@selector(changeMonth:)];
        button.tag = direction;
        button.bordered = NO;
        button.contentTintColor = NSColor.secondaryLabelColor;
        button.frame = NSMakeRect(width-(direction < 0 ? 50 : 24),height-24,24,24);
        [button setAccessibilityLabel:caption];
        [self addSubview:button];
    }
    NSMutableArray *weekdays = [NSMutableArray arrayWithCapacity:7];
    for (NSInteger i = 0; i < 7; i++) {
        NSTextField *weekday = [NSTextField labelWithString:@""];
        weekday.alignment = NSTextAlignmentCenter;
        weekday.textColor = NSColor.secondaryLabelColor;
        weekday.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
        weekday.frame = NSMakeRect(column*i,height-43,column,16);
        [self addSubview:weekday];
        [weekdays addObject:weekday];
    }
    self.weekdays = weekdays;
    NSMutableArray *days = [NSMutableArray arrayWithCapacity:42];
    __weak DeadlineCalendar *weakSelf = self;
    for (NSInteger i = 0; i < 42; i++) {
        DeadlineDayButton *day = [[DeadlineDayButton alloc] initWithFrame:
            NSMakeRect(column*(i%7),height-46-22*(i/7+1),column,22)];
        day.bordered = NO;
        day.focusRingType = NSFocusRingTypeExterior;
        day.target = self;
        day.action = @selector(selectDay:);
        day.moveSelection = ^(NSInteger offset) { [weakSelf moveSelectionBy:offset]; };
        [self addSubview:day];
        [days addObject:day];
    }
    self.days = days;
    return self;
}
- (void)setDateValue:(NSDate *)dateValue {
    _dateValue = dateValue;
    NSDate *month = nil;
    [NSCalendar.autoupdatingCurrentCalendar rangeOfUnit:NSCalendarUnitMonth startDate:&month interval:NULL forDate:dateValue];
    self.visibleMonth = month;
    [self updateDays];
}
- (void)updateDays {
    NSCalendar *calendar = NSCalendar.autoupdatingCurrentCalendar;
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.calendar = calendar;
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    [formatter setLocalizedDateFormatFromTemplate:@"yMMMM"];
    self.monthHeading.stringValue = [formatter stringFromDate:self.visibleMonth];
    NSInteger firstWeekday = calendar.firstWeekday;
    for (NSInteger i = 0; i < 7; i++) {
        self.weekdays[i].stringValue = formatter.veryShortStandaloneWeekdaySymbols[(firstWeekday-1+i)%7];
    }
    formatter.dateStyle = NSDateFormatterFullStyle;
    formatter.timeStyle = NSDateFormatterNoStyle;
    NSInteger weekday = [calendar component:NSCalendarUnitWeekday fromDate:self.visibleMonth];
    NSInteger leadingDays = (weekday - firstWeekday + 7) % 7;
    for (NSInteger i = 0; i < (NSInteger)self.days.count; i++) {
        DeadlineDayButton *button = self.days[i];
        NSDate *date = [calendar dateByAddingUnit:NSCalendarUnitDay value:i-leadingDays toDate:self.visibleMonth options:0];
        button.date = date;
        button.title = [NSString stringWithFormat:@"%ld",[calendar component:NSCalendarUnitDay fromDate:date]];
        button.otherMonth = ![calendar isDate:date equalToDate:self.visibleMonth toUnitGranularity:NSCalendarUnitMonth];
        button.today = [calendar isDateInToday:date];
        button.selectedDay = [calendar isDate:date inSameDayAsDate:self.dateValue];
        [button setAccessibilityLabel:[formatter stringFromDate:date]];
        [button setAccessibilityValue:button.selectedDay ? @"已选中" : nil];
        [button setNeedsDisplay:YES];
    }
    [self.window recalculateKeyViewLoop];
}
- (void)changeMonth:(NSButton *)sender {
    self.visibleMonth = [NSCalendar.autoupdatingCurrentCalendar dateByAddingUnit:NSCalendarUnitMonth
        value:sender.tag toDate:self.visibleMonth options:0];
    [self updateDays];
}
- (void)selectDay:(DeadlineDayButton *)sender {
    BOOL changed = ![NSCalendar.autoupdatingCurrentCalendar isDate:sender.date inSameDayAsDate:self.dateValue];
    self.dateValue = sender.date;
    [self focusSelectionWithRing:NSApp.currentEvent.type == NSEventTypeKeyDown];
    if (changed) self.selectionChanged();
}
- (void)moveSelectionBy:(NSInteger)offset {
    self.dateValue = [NSCalendar.autoupdatingCurrentCalendar dateByAddingUnit:NSCalendarUnitDay
        value:offset toDate:self.dateValue options:0];
    [self focusSelectionWithRing:YES];
    self.selectionChanged();
}
- (void)focusSelectionWithRing:(BOOL)showRing {
    for (DeadlineDayButton *day in self.days) {
        day.focusRingType = showRing ? NSFocusRingTypeExterior : NSFocusRingTypeNone;
        if (day.selectedDay) [self.window makeFirstResponder:day];
    }
}
@end

@interface DeadlineTimeBackground : NSView
@property NSFont *font;
@end

@implementation DeadlineTimeBackground
- (void)drawRect:(NSRect)dirtyRect {
    [[NSColor.labelColor colorWithAlphaComponent:0.09] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:7 yRadius:7] fill];
    NSDictionary *style = @{NSFontAttributeName:self.font, NSForegroundColorAttributeName:NSColor.labelColor};
    NSSize size = [@":" sizeWithAttributes:style];
    [@":" drawAtPoint:NSMakePoint(round(NSMidX(self.bounds)-size.width/2),
        round(NSMidY(self.bounds)-size.height/2)) withAttributes:style];
}
@end

static NSInteger timeValue(NSString *text, NSInteger maximum) {
    if (text.length < 1 || text.length > 2) return -1;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar digit = [text characterAtIndex:i];
        if (digit < '0' || digit > '9') return -1;
    }
    return text.integerValue <= maximum ? text.integerValue : -1;
}

@interface DeadlineTimeFormatter : NSFormatter
@end

@implementation DeadlineTimeFormatter
- (NSString *)stringForObjectValue:(id)value { return value; }
- (BOOL)getObjectValue:(out id *)value forString:(NSString *)string errorDescription:(out NSString **)error {
    if (value) *value = string;
    return YES;
}
- (BOOL)isPartialStringValid:(NSString *)partial newEditingString:(NSString **)replacement
    errorDescription:(NSString **)error {
    return !partial.length || timeValue(partial,99) >= 0;
}
@end

@interface DeadlineTimeField : NSTextField <NSTextFieldDelegate>
@property NSInteger maximum;
@property(copy) void (^valueChanged)(void);
@property(copy) NSDictionary<NSAttributedStringKey,id> *originalSelectionStyle;
@property BOOL keyboardFocus;
- (NSInteger)timeValue;
- (void)setTimeValue:(NSInteger)value;
@end

@implementation DeadlineTimeField
- (NSInteger)timeValue {
    return timeValue(self.currentEditor ? self.currentEditor.string : self.stringValue,self.maximum);
}
- (void)setTimeValue:(NSInteger)value {
    NSString *text = [NSString stringWithFormat:@"%02ld", value];
    self.stringValue = text;
    if (self.currentEditor) {
        self.currentEditor.string = text;
        [self.currentEditor setSelectedRange:NSMakeRange(0,text.length)];
    }
}
- (void)mouseDown:(NSEvent *)event {
    [self selectText:nil];
}
- (void)selectText:(id)sender {
    [super selectText:sender];
    [self updateEditorFocus];
}
- (BOOL)becomeFirstResponder {
    BOOL focused = [super becomeFirstResponder];
    if (focused) [self updateEditorFocus];
    return focused;
}
- (void)updateEditorFocus {
    NSTextView *editor = (NSTextView *)self.currentEditor;
    if (!editor) return;

    // The window shares this field editor with other text fields.
    if (!self.originalSelectionStyle) self.originalSelectionStyle = editor.selectedTextAttributes;
    self.keyboardFocus = NSApp.currentEvent.type != NSEventTypeLeftMouseDown;
    editor.selectedTextAttributes = self.keyboardFocus ?
        @{NSBackgroundColorAttributeName:NSColor.clearColor, NSForegroundColorAttributeName:NSColor.labelColor} :
        self.originalSelectionStyle;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    if (!self.keyboardFocus || !self.currentEditor) return;

    [NSColor.controlAccentColor setFill];
    CGFloat bottom = self.isFlipped ? NSMaxY(self.bounds)-2.5 : NSMinY(self.bounds)+1;
    NSRect underline = NSMakeRect(NSMidX(self.bounds)-8.5,bottom,17,1.5);
    [[NSBezierPath bezierPathWithRoundedRect:underline xRadius:0.75 yRadius:0.75] fill];
}
- (void)textDidChange:(NSNotification *)notification {
    [super textDidChange:notification];
    self.valueChanged();
}
- (void)textDidEndEditing:(NSNotification *)notification {
    NSTextView *editor = notification.object;
    if (self.originalSelectionStyle) editor.selectedTextAttributes = self.originalSelectionStyle;
    self.originalSelectionStyle = nil;
    self.keyboardFocus = NO;
    [self setNeedsDisplay:YES];
    [super textDidEndEditing:notification];
    NSInteger value = timeValue(self.stringValue,self.maximum);
    if (value >= 0) [self setTimeValue:value];
}
- (void)adjustBy:(NSInteger)amount {
    NSInteger value = MAX(0,self.timeValue);
    NSInteger count = self.maximum + 1;
    [self setTimeValue:(value + amount + count) % count];
    self.valueChanged();
}
- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)command {
    if (command == @selector(moveUp:) || command == @selector(moveDown:)) {
        [self adjustBy:command == @selector(moveUp:) ? 1 : -1];
        return YES;
    }
    return NO;
}
@end

typedef NS_ENUM(NSInteger, PanelAppearance) {
    PanelAppearanceSystem,
    PanelAppearanceLight,
    PanelAppearanceDark
};

typedef NS_ENUM(NSInteger, DurationSegment) {
    DurationSegmentSixHours,
    DurationSegmentEightHours,
    DurationSegmentCustom
};

static NSString *const panelAppearanceKey = @"panelAppearance";

@interface CaffeineBar : NSObject <NSApplicationDelegate, NSPopoverDelegate>
@property(strong) NSStatusItem *item;
@property(strong) Monitor *monitor;
@property(strong) GlassPanel *panel;
@property(strong) id outsideClick;
@property(strong) NSImageView *symbol;
@property(strong) NSTextField *heading;
@property(strong) NSSwitch *power;
@property(nonatomic) BOOL appearanceMenuOpen;
@property(strong) PanelSegmentedControl *duration;
@property NSInteger presetHours;
@property(strong) NSTextField *deadlineSummary;
@property BOOL durationUpdateFailed;
@property(strong) NSTextField *detail;
@property(strong) NSPopover *deadlinePopover;
@property(nonatomic) BOOL deadlineEditing;
@property(strong) DeadlineCalendar *deadlineDate;
@property(strong) DeadlineTimeField *deadlineHour;
@property(strong) DeadlineTimeField *deadlineMinute;
@property(strong) NSDate *lastConfirmedDeadline;
@property(strong) NSDate *pendingDeadline;
@property(copy) NSString *deadlineOperationError;
@property(strong) NSTextField *deadlineMessage;
@property(strong) NSButton *deadlineConfirm;
@property(strong) NSTimer *editorTimer;
@property(strong) NSDate *absoluteDeadline;
@property(nonatomic) BOOL deadlineRenewalPending;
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
    self.duration = [[PanelSegmentedControl alloc] initWithFrame:NSMakeRect(135,325,275,30)
        labels:@[@"6 小时", @"8 小时", @"自定义…"] target:self action:@selector(choose:)];
    self.duration.reselectableSegment = DurationSegmentCustom;
    [self.duration setAccessibilityLabel:@"保持唤醒时长"];
    self.presetHours = [NSUserDefaults.standardUserDefaults integerForKey:@"hours"] == 8 ? 8 : 6;
    [body addSubview:self.duration];
    NSTextField *durationLabel = [NSTextField labelWithString:@"持续时长"];
    durationLabel.frame = NSMakeRect(20,332,107,19);
    [body addSubview:durationLabel];
    self.deadlineSummary = [NSTextField labelWithString:@""];
    self.deadlineSummary.frame = NSMakeRect(135,308,273,16);
    self.deadlineSummary.alignment = NSTextAlignmentRight;
    self.deadlineSummary.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    self.deadlineSummary.textColor = NSColor.labelColor;
    [body addSubview:self.deadlineSummary];
    NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(20,305,390,1)];
    separator.boxType = NSBoxSeparator;
    [body addSubview:separator];
    self.monitor = [[Monitor alloc] initWithFrame:NSMakeRect(20,51,390,245) inView:body];
    [self buildDeadlinePopover];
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
    self.panel.didOrderOut = ^{
        [weakSelf.deadlinePopover close];
        [weakSelf.monitor stop];
    };
    self.outsideClick = [NSEvent addGlobalMonitorForEventsMatchingMask:
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown
        handler:^(NSEvent *event){
            if (!weakSelf.appearanceMenuOpen && ![weakSelf mouseOverStatusButton]) [weakSelf.panel orderOut:nil];
        }];
    [NSEvent addLocalMonitorForEventsMatchingMask:
        NSEventMaskKeyDown | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown
        handler:^NSEvent *(NSEvent *event) {
            if (!weakSelf.panel.visible || weakSelf.appearanceMenuOpen) return event;
            if (event.type == NSEventTypeKeyDown && event.keyCode == 53) {
                if (weakSelf.deadlineEditing) [weakSelf cancelDeadline:nil];
                else [weakSelf.panel orderOut:nil];
                return nil;
            }
            if (event.type != NSEventTypeKeyDown && weakSelf.deadlineEditing && event.window == weakSelf.panel) {
                [weakSelf cancelDeadline:nil];
            }
            return event;
        }];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(clockChanged:) name:NSSystemClockDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(clockChanged:) name:NSSystemTimeZoneDidChangeNotification object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(systemWoke:) name:NSWorkspaceDidWakeNotification object:nil];
    [self refresh];
}
- (void)buildDeadlinePopover {
    NSSize size = NSMakeSize(224,272);
    CGFloat left = 12, right = size.width - left, width = right - left;
    NSView *content = [[NSView alloc] initWithFrame:(NSRect){NSZeroPoint,size}];
    __weak CaffeineBar *weakSelf = self;
    void (^validateEditedInput)(void) = ^{
        weakSelf.deadlineOperationError = nil;
        [weakSelf validateDeadline];
    };

    CGFloat timeRowY = 54;
    self.deadlineDate = [[DeadlineCalendar alloc] initWithFrame:NSMakeRect(left,timeRowY+32,width,178)];
    self.deadlineDate.selectionChanged = validateEditedInput;
    [content addSubview:self.deadlineDate];
    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(left,timeRowY+28,width,1)];
    divider.boxType = NSBoxSeparator;
    [content addSubview:divider];

    NSTextField *label = [NSTextField labelWithString:@"截止时间"];
    label.frame = NSMakeRect(left,timeRowY+2,76,20);
    label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    [content addSubview:label];

    DeadlineTimeBackground *time = [[DeadlineTimeBackground alloc] initWithFrame:NSMakeRect(right-64,timeRowY,64,26)];
    [content addSubview:time];
    NSFont *digits = [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightMedium];
    time.font = digits;
    self.deadlineHour = [[DeadlineTimeField alloc] initWithFrame:NSMakeRect(8,3,23,20)];
    self.deadlineMinute = [[DeadlineTimeField alloc] initWithFrame:NSMakeRect(33,3,23,20)];
    self.deadlineHour.maximum = 23;
    self.deadlineMinute.maximum = 59;
    [self.deadlineHour setAccessibilityLabel:@"小时（24 小时制）"];
    [self.deadlineMinute setAccessibilityLabel:@"分钟"];
    for (DeadlineTimeField *field in @[self.deadlineHour,self.deadlineMinute]) {
        field.delegate = field;
        field.formatter = [DeadlineTimeFormatter new];
        field.font = digits;
        field.alignment = NSTextAlignmentCenter;
        field.bordered = NO;
        field.bezeled = NO;
        field.drawsBackground = NO;
        field.focusRingType = NSFocusRingTypeNone;
        field.cell.scrollable = YES;
        field.valueChanged = validateEditedInput;
        [time addSubview:field];
    }
    self.deadlineHour.nextKeyView = self.deadlineMinute;

    self.deadlineMessage = [NSTextField labelWithString:@""];
    self.deadlineMessage.font = [NSFont systemFontOfSize:11];
    self.deadlineMessage.textColor = NSColor.systemRedColor;
    self.deadlineMessage.frame = NSMakeRect(left,timeRowY-19,width,15);
    [content addSubview:self.deadlineMessage];

    NSButton *cancel = [NSButton buttonWithTitle:@"取消" target:self action:@selector(cancelDeadline:)];
    cancel.controlSize = NSControlSizeSmall;
    cancel.frame = NSMakeRect(right-111,7,54,24);
    [content addSubview:cancel];
    self.deadlineConfirm = [NSButton buttonWithTitle:@"确定" target:self action:@selector(confirmDeadline:)];
    self.deadlineConfirm.controlSize = NSControlSizeSmall;
    self.deadlineConfirm.frame = NSMakeRect(right-49,7,54,24);
    self.deadlineConfirm.keyEquivalent = @"\r";
    [content addSubview:self.deadlineConfirm];

    NSViewController *controller = [NSViewController new];
    controller.view = content;
    self.deadlinePopover = [NSPopover new];
    self.deadlinePopover.contentViewController = controller;
    self.deadlinePopover.contentSize = size;
    self.deadlinePopover.behavior = NSPopoverBehaviorApplicationDefined;
    self.deadlinePopover.delegate = self;
}
- (void)openDeadlineEditor:(id)sender {
    if (self.deadlineEditing) return;
    self.deadlineOperationError = nil;
    NSDate *now = NSDate.date;
    NSDate *initial = self.absoluteDeadline;
    if ([initial timeIntervalSinceDate:now] <= 0) initial = self.pendingDeadline;
    if ([initial timeIntervalSinceDate:now] <= 0) initial = self.lastConfirmedDeadline;
    if ([initial timeIntervalSinceDate:now] <= 0) initial = tomorrowAtNine(now);
    self.deadlineDate.dateValue = initial;
    NSDateComponents *time = [NSCalendar.autoupdatingCurrentCalendar
        components:NSCalendarUnitHour | NSCalendarUnitMinute fromDate:initial];
    [self.deadlineHour setTimeValue:time.hour];
    [self.deadlineMinute setTimeValue:time.minute];
    [self validateDeadline];
    self.deadlineEditing = YES;
    self.duration.showsReselectablePreview = YES;
    self.deadlinePopover.appearance = self.panel.appearance;
    NSRect anchor = self.duration.bounds;
    anchor.size.width /= self.duration.segmentCount;
    anchor.origin.x += NSWidth(anchor) * DurationSegmentCustom;
    [self.deadlinePopover showRelativeToRect:NSInsetRect(anchor,2,2) ofView:self.duration preferredEdge:NSMinYEdge];
    [self.deadlineDate focusSelectionWithRing:NSApp.currentEvent.type == NSEventTypeKeyDown];
    __weak CaffeineBar *weakSelf = self;
    self.editorTimer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        [weakSelf validateDeadline];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.editorTimer forMode:NSRunLoopCommonModes];
}
- (void)popoverDidClose:(NSNotification *)notification {
    [self.editorTimer invalidate];
    self.editorTimer = nil;
    if (self.panel.visible && !self.panel.keyWindow) [self.panel makeKeyWindow];
    self.deadlineEditing = NO;
    self.deadlineOperationError = nil;
    self.duration.showsReselectablePreview = NO;
}
- (void)cancelDeadline:(id)sender {
    [self.deadlinePopover close];
}
- (NSDate *)draftDeadline {
    NSCalendar *calendar = NSCalendar.autoupdatingCurrentCalendar;
    NSInteger hour = self.deadlineHour.timeValue, minute = self.deadlineMinute.timeValue;
    if (hour < 0 || minute < 0) return nil;
    NSDate *day = self.deadlineDate.dateValue;
    NSDate *date = [calendar dateBySettingHour:hour minute:minute second:0 ofDate:day options:NSCalendarMatchStrictly];
    return date && [calendar isDate:date inSameDayAsDate:day] ? date : nil;
}
- (BOOL)validateDeadline {
    NSDate *date = self.draftDeadline;
    BOOL valid = date.timeIntervalSinceNow > 0;
    self.deadlineConfirm.enabled = valid;
    NSString *inputError = !date ? @"请选择有效的本地时间" : valid ? @"" : @"请选择未来时间";
    self.deadlineMessage.stringValue = self.deadlineOperationError ?: inputError;
    return valid;
}
- (void)confirmDeadline:(id)sender {
    [self.deadlineHour.window makeFirstResponder:nil];
    self.deadlineOperationError = nil;
    if (self.assertion && self.remainingTime <= 0) [self stop];
    if (![self validateDeadline]) return;

    NSDate *date = self.draftDeadline;
    self.durationUpdateFailed = NO;
    if (self.assertion) {
        if (![self activateFrom:self.start durationEnd:0 deadline:date]) {
            self.deadlineOperationError = @"无法保持唤醒，请重试";
            [self validateDeadline];
            return;
        }
    } else {
        self.pendingDeadline = date;
    }
    self.lastConfirmedDeadline = date;
    [self refresh];
    [self.deadlinePopover close];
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
    if (self.appearanceMenuOpen || self.deadlineEditing) return;
    NSEventType type = NSApp.currentEvent.type;
    BOOL mouseClick = NSEvent.pressedMouseButtons || type == NSEventTypeLeftMouseUp || type == NSEventTypeRightMouseUp;
    if (!mouseClick || ![self mouseOverStatusButton]) [self.panel orderOut:nil];
}
- (void)frontAppChanged:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!self.appearanceMenuOpen && !self.deadlineEditing && self.panel.visible && app && app.processIdentifier != NSProcessInfo.processInfo.processIdentifier) {
        [self.panel orderOut:nil];
    }
}
- (NSInteger)hours {
    return self.presetHours;
}
- (void)reflectDurationSelection {
    NSDate *selectedDeadline = self.absoluteDeadline ?: self.pendingDeadline;
    DurationSegment selection = selectedDeadline ? DurationSegmentCustom :
        self.hours == 8 ? DurationSegmentEightHours : DurationSegmentSixHours;
    if (self.duration.selectedSegment != selection) self.duration.selectedSegment = selection;
    self.deadlineSummary.hidden = !selectedDeadline;
    self.deadlineSummary.stringValue = selectedDeadline ?
        [@"截止时间　" stringByAppendingString:localDeadlineDescription(selectedDeadline, NSDate.date)] : @"";
}
- (void)choose:(id)sender {
    DurationSegment selection = self.duration.selectedSegment;
    if (selection == DurationSegmentCustom) {
        [self openDeadlineEditor:sender];
        [self reflectDurationSelection];
        return;
    }
    self.durationUpdateFailed = NO;
    if (self.assertion && self.remainingTime <= 0) [self stop];

    NSInteger hours = selection == DurationSegmentEightHours ? 8 : 6;
    NSTimeInterval newEnd = self.start + hours * 3600;
    BOOL endSession = self.assertion && newEnd <= continuousSeconds();
    if (self.assertion && !endSession && ![self activateFrom:self.start durationEnd:newEnd deadline:nil]) {
        endSession = newEnd <= continuousSeconds();
        if (!endSession) {
            self.durationUpdateFailed = YES;
            [self refresh];
            return;
        }
    }
    self.presetHours = hours;
    self.pendingDeadline = nil;
    [NSUserDefaults.standardUserDefaults setInteger:hours forKey:@"hours"];
    if (endSession) [self stop];
    else [self refresh];
}
- (NSTimeInterval)remainingTime {
    return self.absoluteDeadline ? self.absoluteDeadline.timeIntervalSinceNow : self.end - continuousSeconds();
}
- (BOOL)replaceAssertionFor:(NSTimeInterval)remaining {
    IOPMAssertionID replacement = 0;
    IOReturn result = IOPMAssertionCreateWithDescription(kIOPMAssertionTypePreventUserIdleSystemSleep, CFSTR("CaffeineBar"), NULL, NULL, NULL, remaining, kIOPMAssertionTimeoutActionRelease, &replacement);
    if (result != kIOReturnSuccess) return NO;
    if (self.assertion) IOPMAssertionRelease(self.assertion);
    self.assertion = replacement;
    return YES;
}
- (BOOL)applyFrom:(NSTimeInterval)start {
    NSTimeInterval end = start + self.hours * 3600;
    if (end <= continuousSeconds()) {
        [self stop];
        return YES;
    }
    return [self activateFrom:start durationEnd:end deadline:nil];
}
- (BOOL)activateFrom:(NSTimeInterval)start durationEnd:(NSTimeInterval)end deadline:(NSDate *)deadline {
    NSTimeInterval remaining = deadline ? deadline.timeIntervalSinceNow : end - continuousSeconds();
    if (remaining <= 0 || ![self replaceAssertionFor:deadline ? deadlineAssertionTimeout(remaining) : remaining]) {
        [self refresh];
        if (!self.deadlineEditing) {
            if (!self.panel.visible) [self show:nil];
            NSString *failure = @"设置失败，请再试一次";
            self.power.toolTip = failure;
            NSAccessibilityPostNotificationWithUserInfo(self.power, NSAccessibilityAnnouncementRequestedNotification,
                @{NSAccessibilityAnnouncementKey:failure, NSAccessibilityPriorityKey:@(NSAccessibilityPriorityHigh)});
        }
        return NO;
    }
    self.start = start;
    self.end = end;
    self.absoluteDeadline = deadline;
    self.deadlineRenewalPending = NO;
    [self tick];
    return YES;
}
- (void)tick {
    [self.timer invalidate];
    NSTimeInterval remaining = self.remainingTime;
    if (remaining <= 0) {
        [self stop];
        return;
    }
    if (self.deadlineRenewalPending) self.deadlineRenewalPending = ![self replaceAssertionFor:deadlineAssertionTimeout(remaining)];
    [self refresh];
    NSTimeInterval next = remaining - (ceil(remaining / 60.0) - 1) * 60;
    if (self.deadlineRenewalPending) next = MIN(next, 1);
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
    self.absoluteDeadline = nil;
    self.deadlineRenewalPending = NO;
    self.durationUpdateFailed = NO;
    [self refresh];
}
- (void)toggle:(id)sender {
    self.durationUpdateFailed = NO;
    if (self.assertion && self.remainingTime > 0) {
        [self stop];
        return;
    }
    if (self.assertion) [self stop];

    NSDate *deadline = self.pendingDeadline;
    if (!deadline) {
        [self applyFrom:continuousSeconds()];
    } else if (deadline.timeIntervalSinceNow <= 0) {
        [self refresh];
        NSAccessibilityPostNotificationWithUserInfo(self.power, NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey:self.detail.stringValue,
              NSAccessibilityPriorityKey:@(NSAccessibilityPriorityHigh)});
    } else if ([self activateFrom:continuousSeconds() durationEnd:0 deadline:deadline]) {
        self.pendingDeadline = nil;
    }
}
- (void)refresh {
    BOOL on = self.assertion != 0;
    self.power.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    self.power.toolTip = @"防止 Mac 因空闲而睡眠";
    self.heading.stringValue = on ? @"正在保持唤醒" : @"防睡眠已关闭";
    [self reflectDurationSelection];
    NSString *status = @"已关闭";
    if (on) {
        NSTimeInterval remaining = self.remainingTime;
        NSInteger minutes = MAX(1, (NSInteger)ceil(remaining / 60));
        NSString *left = minutes >= 60 ? [NSString stringWithFormat:@"%ld 小时 %ld 分",minutes / 60,minutes % 60] : [NSString stringWithFormat:@"%ld 分",minutes];
        if (self.absoluteDeadline) {
            status = [NSString stringWithFormat:@"保持唤醒至%@ · 剩余 %@",localDeadlineDescription(self.absoluteDeadline,NSDate.date),left];
        } else {
            NSDateFormatter *format = [NSDateFormatter new];
            format.dateFormat = @"HH:mm";
            status = [NSString stringWithFormat:@"剩余 %@ · %@ 结束",left,[format stringFromDate:[NSDate dateWithTimeIntervalSinceNow:remaining]]];
        }
    }
    if (self.deadlineEditing) [self validateDeadline];
    BOOL expiredSelection = self.pendingDeadline && self.pendingDeadline.timeIntervalSinceNow <= 0;
    self.detail.stringValue = on ?
        (self.durationUpdateFailed ? [status stringByAppendingString:@" · 时长更新失败"] : status) :
        expiredSelection ? @"截止时间已过，请重新选择" : @"Mac 按系统设置睡眠";
    NSImage *image = [NSImage imageWithSystemSymbolName:on ? @"cup.and.saucer.fill" : @"cup.and.saucer" accessibilityDescription:@"咖啡因"];
    image.template = YES;
    self.symbol.image = image;
    self.symbol.contentTintColor = on ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    self.item.button.image = image;
    self.item.button.toolTip = [NSString stringWithFormat:@"%@\n单击打开面板", status];
}
- (void)clockChanged:(NSNotification *)note {
    if (self.assertion) {
        self.deadlineRenewalPending = self.absoluteDeadline != nil;
        [self tick];
    }
    if (self.deadlineEditing) [self validateDeadline];
}
- (void)systemWoke:(NSNotification *)note {
    [self clockChanged:note];
    if (self.panel.visible) [self.monitor restartAfterWake];
}
- (void)show:(id)sender {
    if (self.assertion) [self tick];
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
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        if (arguments.count > 2 && [arguments[1] isEqualToString:@"--read-ranking-icons"]) {
            return WriteRankingIcons([arguments subarrayWithRange:NSMakeRange(2, arguments.count - 2)]);
        }
        NSApplication *app = NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) CaffeineBar *delegate = [CaffeineBar new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
