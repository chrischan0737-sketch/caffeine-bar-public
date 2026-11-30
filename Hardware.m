#import "Hardware.h"
#import <sys/mount.h>
#import <unistd.h>

StartupDiskCapacity ReadStartupDiskCapacity(void) {
    const char *path = access("/System/Volumes/Data", F_OK) == 0 ? "/System/Volumes/Data" : "/";
    struct statfs fs;
    if (statfs(path, &fs) != 0 || !fs.f_blocks) return (StartupDiskCapacity){0,0};
    return (StartupDiskCapacity){MIN(fs.f_bavail, fs.f_blocks) * fs.f_bsize, fs.f_blocks * fs.f_bsize};
}

static NSString *textValue(id value) {
    if ([value isKindOfClass:NSString.class] && [value length]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return nil;
}

static NSString *coreDescription(id value) {
    NSString *text = textValue(value);
    NSArray *counts = [[text stringByReplacingOccurrencesOfString:@"proc " withString:@""] componentsSeparatedByString:@":"];
    NSInteger total = [counts.firstObject integerValue];
    if (total < 1) return @"";
    if (counts.count >= 4) {
        NSInteger performance = [counts[2] integerValue], efficiency = [counts[3] integerValue];
        if (performance > 0 && efficiency > 0 && performance + efficiency == total)
            return [NSString stringWithFormat:@"%ld 核心（%ld 性能核 + %ld 能效核）",total,performance,efficiency];
    }
    return [NSString stringWithFormat:@"%ld 核心",total];
}

static NSDictionary *hardwareReport(void) {
    NSTask *task = [NSTask new];
    NSPipe *output = [NSPipe pipe];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/system_profiler"];
    task.arguments = @[@"-json", @"-detailLevel", @"mini", @"-timeout", @"5",
                       @"SPHardwareDataType", @"SPDisplaysDataType", @"SPPowerDataType"];
    task.standardOutput = output;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:nil]) return @{};
    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [json isKindOfClass:NSDictionary.class] ? json : @{};
}

static NSDictionary *hardwareDetails(void) {
    NSDictionary *report = hardwareReport();
    NSDictionary *mac = [report[@"SPHardwareDataType"] firstObject];
    NSMutableArray *graphics = [NSMutableArray array], *displays = [NSMutableArray array];
    for (NSDictionary *adapter in report[@"SPDisplaysDataType"]) {
        NSString *name = textValue(adapter[@"sppci_model"]);
        NSString *cores = textValue(adapter[@"sppci_cores"]);
        if (name) [graphics addObject:cores ? [NSString stringWithFormat:@"%@ · %@ 核 GPU",name,cores] : name];
        for (NSDictionary *display in adapter[@"spdisplays_ndrvs"]) {
            NSString *kind = textValue(display[@"spdisplays_display_type"]);
            NSString *displayName = [kind hasPrefix:@"spdisplays_built-in"] ? @"内建显示器" :
                (textValue(display[@"_name"]) ?: @"外接显示器");
            NSString *resolution = textValue(display[@"_spdisplays_pixels"]);
            [displays addObject:resolution ?
                [NSString stringWithFormat:@"%@ · 当前渲染 %@",displayName,[resolution stringByReplacingOccurrencesOfString:@" x " withString:@" × "]] : displayName];
        }
    }
    StartupDiskCapacity disk = ReadStartupDiskCapacity();
    double memoryGB = NSProcessInfo.processInfo.physicalMemory / 1073741824.0;
    NSString *chip = textValue(mac[@"chip_type"]) ?: textValue(mac[@"cpu_type"]);
    NSString *cores = coreDescription(mac[@"number_processors"]);
    NSString *processor = chip && cores.length ? [NSString stringWithFormat:@"%@ · %@",chip,cores] : (chip ?: @"读取不到芯片型号");
    NSString *display = displays.count ? [displays componentsJoinedByString:@"；"] : @"暂无显示器数据";
    NSString *battery = @"未检测到内建电池";
    for (NSDictionary *entry in report[@"SPPowerDataType"]) {
        NSDictionary *charge = entry[@"sppower_battery_charge_info"];
        NSDictionary *health = entry[@"sppower_battery_health_info"];
        if (!charge && !health) continue;
        NSMutableArray *parts = [NSMutableArray array];
        NSString *percent = textValue(charge[@"sppower_battery_state_of_charge"]);
        NSString *cycles = textValue(health[@"sppower_battery_cycle_count"]);
        NSString *maximum = textValue(health[@"sppower_battery_health_maximum_capacity"]);
        if (percent) {
            if (![percent hasSuffix:@"%"]) percent = [percent stringByAppendingString:@"%"];
            [parts addObject:[@"电量 " stringByAppendingString:percent]];
        }
        if (cycles) [parts addObject:[NSString stringWithFormat:@"循环 %@ 次",cycles]];
        if (maximum) [parts addObject:[@"最大容量 " stringByAppendingString:maximum]];
        battery = parts.count ? [parts componentsJoinedByString:@" · "] : @"暂无电池数据";
        break;
    }
    if (!report[@"SPPowerDataType"]) battery = @"暂无电池数据";
    return @{@"model":textValue(mac[@"machine_name"]) ?: @"这台 Mac",
             @"processor":processor,
             @"graphics":graphics.count ? [graphics componentsJoinedByString:@"；"] : @"暂无图形处理器数据",
             @"displays":display,
             @"memory":[NSString stringWithFormat:@"%.0f GB %@",memoryGB,chip && [chip hasPrefix:@"Apple"] ? @"统一内存" : @"内存"],
             @"disk":disk.total ? [NSString stringWithFormat:@"可用 %.1f GB / 总容量 %.1f GB",disk.available / 1e9,disk.total / 1e9] : @"暂无存储数据",
             @"battery":battery};
}

@interface HardwareRowsView : NSView
@end
@implementation HardwareRowsView
- (BOOL)isFlipped { return YES; }
@end

@interface HardwareDetailsView ()
@property NSTextField *model;
@property NSScrollView *scroll;
@property NSArray<NSString *> *keys;
@property NSDictionary<NSString *, NSTextField *> *values;
@property NSArray<NSView *> *rows;
@property NSUInteger refreshGeneration;
@property dispatch_queue_t reportQueue;
@end

@implementation HardwareDetailsView
- (instancetype)initWithFrame:(NSRect)frame backTarget:(id)target action:(SEL)action {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.reportQueue = dispatch_queue_create("org.caffeinebar.macos.hardware", DISPATCH_QUEUE_SERIAL);
    CGFloat width = NSWidth(self.bounds), height = NSHeight(self.bounds);
    NSButton *back = [NSButton buttonWithTitle:@"系统概览" target:target action:action];
    back.bordered = NO;
    back.image = [NSImage imageWithSystemSymbolName:@"chevron.left" accessibilityDescription:nil];
    back.imagePosition = NSImageLeading;
    back.contentTintColor = NSColor.controlAccentColor;
    back.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    [back setAccessibilityLabel:@"返回系统概览"];
    [back sizeToFit];
    back.frame = NSMakeRect(0,height-27,MAX(82,NSWidth(back.frame)),26);
    [self addSubview:back];

    NSTextField *title = [NSTextField labelWithString:@"硬件详情"];
    title.frame = NSMakeRect(110,height-23,width-220,20);
    title.alignment = NSTextAlignmentCenter;
    title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    [self addSubview:title];

    self.model = [NSTextField labelWithString:@"这台 Mac"];
    self.model.frame = NSMakeRect(0,height-53,width-116,20);
    self.model.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    self.model.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:self.model];
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *versionText = version.patchVersion ?
        [NSString stringWithFormat:@"macOS %ld.%ld.%ld",version.majorVersion,version.minorVersion,version.patchVersion] :
        [NSString stringWithFormat:@"macOS %ld.%ld",version.majorVersion,version.minorVersion];
    NSTextField *os = [NSTextField labelWithString:versionText];
    os.frame = NSMakeRect(width-116,height-52,116,18);
    os.alignment = NSTextAlignmentRight;
    os.textColor = NSColor.labelColor;
    os.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    [self addSubview:os];

    self.scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0,-8,width,height-55)];
    self.scroll.drawsBackground = NO;
    self.scroll.borderType = NSNoBorder;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    self.scroll.scrollerStyle = NSScrollerStyleOverlay;
    self.scroll.documentView = [[HardwareRowsView alloc] initWithFrame:self.scroll.contentView.bounds];
    [self addSubview:self.scroll];
    NSArray *descriptors = @[
        @[@"processor", @"芯片", @"cpu"],
        @[@"graphics", @"GPU", @"rectangle.on.rectangle"],
        @[@"displays", @"显示器", @"display"],
        @[@"memory", @"内存", @"memorychip"],
        @[@"disk", @"启动磁盘", @"internaldrive"],
        @[@"battery", @"电池", @"battery.75percent"]
    ];
    NSMutableArray *keys = [NSMutableArray array], *rows = [NSMutableArray array];
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSArray *descriptor in descriptors) {
        NSView *row = [HardwareRowsView new];
        [self.scroll.documentView addSubview:row];
        NSBox *separator = [[NSBox alloc] initWithFrame:NSMakeRect(0,0,width,1)];
        separator.boxType = NSBoxSeparator;
        [row addSubview:separator];
        NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(1,8,15,15)];
        icon.image = [NSImage imageWithSystemSymbolName:descriptor[2] accessibilityDescription:nil];
        icon.contentTintColor = NSColor.secondaryLabelColor;
        [row addSubview:icon];
        NSTextField *label = [NSTextField labelWithString:descriptor[1]];
        label.frame = NSMakeRect(24,6,66,20);
        label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        [row addSubview:label];
        NSTextField *value = [NSTextField wrappingLabelWithString:@"正在读取…"];
        value.alignment = NSTextAlignmentRight;
        value.lineBreakMode = NSLineBreakByCharWrapping;
        value.maximumNumberOfLines = 0;
        value.selectable = YES;
        value.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
        [row addSubview:value];
        [keys addObject:descriptor[0]];
        [rows addObject:row];
        fields[descriptor[0]] = value;
    }
    self.keys = keys;
    self.rows = rows;
    self.values = fields;
    [self layoutRows];
    return self;
}
- (void)layoutRows {
    CGFloat width = NSWidth(self.scroll.contentView.bounds);
    CGFloat valueX = 94, valueWidth = width - valueX - 9;
    CGFloat y = 0;
    for (NSUInteger i=0; i<self.rows.count; i++) {
        NSTextField *value = self.values[self.keys[i]];
        NSSize size = [value.cell cellSizeForBounds:NSMakeRect(0,0,valueWidth,CGFLOAT_MAX)];
        CGFloat valueHeight = MAX(19,ceil(size.height));
        value.frame = NSMakeRect(valueX,6,valueWidth,valueHeight);
        CGFloat rowSpacing = i + 1 == self.rows.count ? 10 : 13;
        CGFloat rowHeight = valueHeight + rowSpacing;
        self.rows[i].frame = NSMakeRect(0,y,width,rowHeight);
        self.rows[i].subviews.firstObject.frame = NSMakeRect(0,0,width-9,1);
        y += rowHeight;
    }
    [self.scroll.documentView setFrameSize:NSMakeSize(width,MAX(y,NSHeight(self.scroll.contentView.bounds)))];
}
- (void)applyDetails:(NSDictionary *)details {
    self.model.stringValue = details[@"model"];
    self.model.toolTip = self.model.stringValue;
    [self.values enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSTextField *field, BOOL *stop) {
        field.stringValue = details[key];
    }];
    [self layoutRows];
}
- (void)refresh {
    [self.scroll.contentView scrollToPoint:NSZeroPoint];
    [self.scroll reflectScrolledClipView:self.scroll.contentView];
    NSUInteger generation = ++self.refreshGeneration;
    dispatch_async(self.reportQueue, ^{
        if (self.refreshGeneration != generation) return;
        NSDictionary *details = hardwareDetails();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.refreshGeneration == generation) [self applyDetails:details];
        });
    });
}
- (void)cancelRefresh {
    self.refreshGeneration++;
}
@end
