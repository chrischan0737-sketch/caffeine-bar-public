#import "Monitor.h"
#import "Hardware.h"
#import <SystemConfiguration/SystemConfiguration.h>
#import <IOKit/IOKitLib.h>
#import <stddef.h>
#import <mach/mach.h>
#import <libproc.h>
#import <sys/sysctl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <net/if_mib.h>
#import <netdb.h>

static double now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9; }

static NSDictionary *networkCounters(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return nil;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray *> *addresses = [NSMutableDictionary dictionary];
    for (struct ifaddrs *item = list; item; item = item->ifa_next) {
        if (!item->ifa_addr || (item->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING)) continue;
        const char *name = item->ifa_name;
        // macOS Ethernet and Wi-Fi BSD devices. Exclude tunnels, loopback, bridges and peer-to-peer links.
        if (strncmp(name, "en", 2) != 0 || !name[2] || strspn(name + 2, "0123456789") != strlen(name + 2)) continue;
        NSString *key = @(name);
        int family = item->ifa_addr->sa_family;
        if (family == AF_INET || family == AF_INET6) {
            char address[NI_MAXHOST];
            if (getnameinfo(item->ifa_addr, item->ifa_addr->sa_len, address, sizeof(address), NULL, 0, NI_NUMERICHOST) == 0) {
                if (!addresses[key]) addresses[key] = [NSMutableArray array];
                [addresses[key] addObject:@(address)];
            }
        } else if (family == AF_LINK) {
            unsigned int index = if_nametoindex(name);
            int mib[] = {CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, (int)index, IFDATA_GENERAL};
            struct ifmibdata data;
            size_t size = sizeof(data);
            if (index && sysctl(mib, 6, &data, &size, NULL, 0) == 0 && size == sizeof(data)) {
                result[key] = @[@(data.ifmd_data.ifi_ibytes), @(data.ifmd_data.ifi_obytes), @(index),
                                @(data.ifmd_data.ifi_lastchange.tv_sec), @(data.ifmd_data.ifi_lastchange.tv_usec)];
            }
        }
    }
    freeifaddrs(list);
    for (NSString *key in result.allKeys) {
        result[key] = [result[key] arrayByAddingObject:[addresses[key] sortedArrayUsingSelector:@selector(compare:)] ?: @[]];
    }
    return result;
}

static NSArray *networkRoute(void) {
    NSMutableArray *route = [NSMutableArray array];
    for (NSString *key in @[@"State:/Network/Global/IPv4", @"State:/Network/Global/IPv6"]) {
        NSDictionary *value = CFBridgingRelease(SCDynamicStoreCopyValue(NULL, (__bridge CFStringRef)key));
        [route addObject:@[value[@"PrimaryInterface"] ?: @"", value[@"PrimaryService"] ?: @"", value[@"Router"] ?: @""]];
    }
    return route;
}

static NSArray *networkRates(NSDictionary *before, NSDictionary *after, double elapsed) {
    if (!before.count || elapsed <= 0 || elapsed > 3 ||
        ![[NSSet setWithArray:before.allKeys] isEqualToSet:[NSSet setWithArray:after.allKeys ?: @[]]]) return nil;
    double down = 0, up = 0;
    for (NSString *name in after) {
        NSArray *a = before[name], *b = after[name];
        if (![[a subarrayWithRange:NSMakeRange(2, a.count - 2)] isEqual:[b subarrayWithRange:NSMakeRange(2, b.count - 2)]]) return nil;
        uint64_t rd = [b[0] unsignedLongLongValue], wr = [b[1] unsignedLongLongValue];
        uint64_t oldRD = [a[0] unsignedLongLongValue], oldWR = [a[1] unsignedLongLongValue];
        if (rd < oldRD || wr < oldWR) return nil;
        down += rd - oldRD;
        up += wr - oldWR;
    }
    return @[@(down / elapsed), @(up / elapsed)];
}

// AppleSMC key reads use an undocumented protocol over the IOKit user client.
// TCMz is the CPU die hotspot on the verified 13-inch M2 MacBook Air.
typedef struct {
    uint32_t size;
    uint32_t type;
    uint8_t attributes;
} SMCKeyInfo;

typedef struct {
    uint32_t key;
    struct { uint8_t major, minor, build, reserved; uint16_t release; } version;
    struct { uint16_t version, length; uint32_t cpu, gpu, memory; } limits;
    SMCKeyInfo info;
    uint8_t result;
    uint8_t status;
    uint8_t command;
    uint32_t index;
    uint8_t bytes[32];
} SMCRequest;

_Static_assert(sizeof(SMCRequest) == 80 && offsetof(SMCRequest, bytes) == 48,
    "Unexpected AppleSMC request layout");

static BOOL supportsCPUTemperature(void) {
    char model[32] = {0};
    size_t length = sizeof(model);
    return sysctlbyname("hw.model", model, &length, NULL, 0) == 0 &&
        length == sizeof("Mac14,2") && !memcmp(model, "Mac14,2", length);
}

static BOOL smcRead(io_connect_t connection, const SMCRequest *request, SMCRequest *response) {
    size_t size = sizeof(*response);
    return IOConnectCallStructMethod(connection, 2, request, sizeof(*request), response, &size) == KERN_SUCCESS &&
        size == sizeof(*response) && response->result == 0;
}

static NSNumber *cpuTemperature(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return nil;
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (result != KERN_SUCCESS) return nil;

    enum { SMCReadKey = 5, SMCReadKeyInfo = 9 };
    SMCRequest request = {.key = 0x54434d7a, .command = SMCReadKeyInfo}; // TCMz
    SMCRequest response = {0};
    float celsius = NAN;
    if (smcRead(connection, &request, &response) && response.info.type == 0x666c7420 && // "flt "
        response.info.size == sizeof(celsius)) {
        request.command = SMCReadKey;
        request.info.size = response.info.size;
        if (smcRead(connection, &request, &response)) memcpy(&celsius, response.bytes, sizeof(celsius));
    }
    IOServiceClose(connection);
    return isfinite(celsius) && celsius > 0 && celsius <= 125 ? @(celsius) : nil;
}

@interface SampleSession : NSObject {
@public
    host_cpu_load_info_data_t priorCPU;
    BOOL hasCPU;
}
@property NSDictionary *network;
@property NSArray *route;
@property double timestamp;
@property NSArray *disk;
@property double diskTime;
@property double temperatureTime;
@property BOOL readsTemperature;
@property BOOL cancelled;
@property(nonatomic) BOOL busy;
@end
@implementation SampleSession
@end

static NSDictionary *overview(SampleSession *session) {
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    host_t host = mach_host_self();
    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count) == KERN_SUCCESS) {
        if (session->hasCPU) {
            uint64_t total = 0, idle = 0;
            for (NSUInteger i = 0; i < CPU_STATE_MAX; i++) {
                uint32_t delta = cpu.cpu_ticks[i] - session->priorCPU.cpu_ticks[i];
                total += delta;
                if (i == CPU_STATE_IDLE) idle = delta;
            }
            if (total) values[@"cpu"] = @((double)(total - idle) / total);
        }
        session->priorCPU = cpu;
        session->hasCPU = YES;
    } else session->hasCPU = NO;

    vm_statistics64_data_t vm;
    count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count) == KERN_SUCCESS) {
        uint64_t total = NSProcessInfo.processInfo.physicalMemory;
        uint64_t appPages = vm.internal_page_count > vm.purgeable_count ? vm.internal_page_count - vm.purgeable_count : 0;
        uint64_t used = MIN(total, (appPages + vm.wire_count + vm.compressor_page_count) * vm_kernel_page_size);
        values[@"memory"] = @[@(used), @(total)];
    }
    mach_port_deallocate(mach_task_self(), host);

    double time = now();
    if (!session.diskTime || time - session.diskTime >= 10) {
        StartupDiskCapacity disk = ReadStartupDiskCapacity();
        session.disk = disk.total ? @[@(disk.available), @(disk.total)] : nil;
        session.diskTime = time;
    }
    if (session.disk) values[@"disk"] = session.disk;
    if (session.readsTemperature && !session.cancelled &&
        (!session.temperatureTime || time - session.temperatureTime >= 4.9)) {
        session.temperatureTime = time;
        values[@"cpuTemperature"] = cpuTemperature() ?: (id)NSNull.null;
    }
    NSDictionary *network = networkCounters();
    double sampledAt = now();
    NSArray *route = networkRoute();
    NSArray *rates = [session.route isEqual:route] ? networkRates(session.network, network, sampledAt - session.timestamp) : nil;
    session.route = route;
    if (rates) values[@"rates"] = rates;
    values[@"time"] = @(sampledAt);
    session.network = network;
    session.timestamp = sampledAt;
    return values;
}

static NSArray *appMemory(NSArray<NSRunningApplication *> *apps) {
    NSMutableArray *rows = [NSMutableArray array];
    for (NSRunningApplication *app in apps) {
        struct rusage_info_v2 info;
        if (proc_pid_rusage(app.processIdentifier, RUSAGE_INFO_V2, (rusage_info_t *)&info) == 0 && info.ri_phys_footprint) {
            [rows addObject:@{@"app":app, @"bytes":@(info.ri_phys_footprint)}];
        }
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"bytes"] compare:a[@"bytes"]];
    }];
    return [rows subarrayWithRange:NSMakeRange(0, MIN(5, rows.count))];
}

// Icon Services can retain the current icon style for the lifetime of a process.
int WriteRankingIcons(NSArray<NSString *> *paths) {
    NSMutableDictionary<NSString *, NSData *> *icons = [NSMutableDictionary dictionary];
    for (NSString *path in paths) {
        NSImage *source = [NSWorkspace.sharedWorkspace iconForFile:path];
        NSSize size = NSMakeSize(42, 42);
        NSImage *snapshot = [[NSImage alloc] initWithSize:size];
        [snapshot lockFocus];
        [source drawInRect:NSMakeRect(0, 0, size.width, size.height)];
        [snapshot unlockFocus];
        NSBitmapImageRep *bitmap = [NSBitmapImageRep imageRepWithData:snapshot.TIFFRepresentation];
        NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png) icons[path] = png;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:icons
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    return data && [NSFileHandle.fileHandleWithStandardOutput writeData:data error:nil] ? 0 : 1;
}

static NSDictionary<NSString *, NSData *> *rankingIcons(NSArray *rows) {
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObject:@"--read-ranking-icons"];
    for (NSDictionary *row in rows) {
        NSRunningApplication *app = row[@"app"];
        NSString *path = app.bundleURL.path;
        if (path.length) [arguments addObject:path];
    }
    if (arguments.count == 1) return nil;

    // A fresh, short-lived reader sees the system style even when the panel has its own appearance.
    NSTask *reader = [NSTask new];
    reader.executableURL = NSBundle.mainBundle.executableURL;
    reader.arguments = arguments;
    NSPipe *output = [NSPipe pipe];
    reader.standardOutput = output;
    reader.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![reader launchAndReturnError:nil]) return nil;
    dispatch_block_t timeout = dispatch_block_create(0, ^{
        if (reader.running) [reader terminate];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), timeout);
    NSData *data = [output.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
    [reader waitUntilExit];
    dispatch_block_cancel(timeout);
    if (reader.terminationStatus != 0 || !data.length) return nil;
    return [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
}

static NSString *capacity(double bytes) { return [NSString stringWithFormat:@"%.1f GB", bytes / 1e9]; }

static NSString *speed(double bytes) {
    if (bytes >= 1e6) return [NSString stringWithFormat:@"%.1f MB/s", bytes / 1e6];
    return [NSString stringWithFormat:@"%.1f KB/s", bytes / 1e3];
}

static NSTextField *label(NSView *parent, NSRect frame, CGFloat size, BOOL secondary) {
    NSTextField *field = [NSTextField labelWithString:@""];
    field.frame = frame;
    field.font = [NSFont systemFontOfSize:size];
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    field.textColor = secondary ? NSColor.secondaryLabelColor : NSColor.labelColor;
    [parent addSubview:field];
    return field;
}

static const NSTimeInterval rateHistoryDuration = 60;

static double roundedScale(double peak) {
    double base = pow(10, floor(log10(peak)));
    double ratio = peak / base;
    return base * (ratio <= 1 ? 1 : ratio <= 2 ? 2 : ratio <= 5 ? 5 : 10);
}

static double ratePlotLimit(NSArray<NSArray *> *points) {
    double peak = 1000;
    for (NSArray *point in points) {
        if (point.count == 3) peak = MAX(peak, MAX([point[1] doubleValue], [point[2] doubleValue]));
    }
    return roundedScale(peak);
}

static void styleRateLine(NSBezierPath *path, BOOL upload) {
    NSColor *color = upload ? NSColor.systemOrangeColor : NSColor.systemBlueColor;
    [color setStroke];
    path.lineWidth = 1.7;
    path.lineCapStyle = NSLineCapStyleRound;
    path.lineJoinStyle = NSLineJoinStyleRound;
    if (upload) {
        CGFloat dash[] = {3, 3};
        [path setLineDash:dash count:2 phase:0];
    }
}

@interface RateLegendMark : NSView
@property BOOL upload;
@end
@implementation RateLegendMark
- (void)drawRect:(NSRect)rect {
    NSBezierPath *path = [NSBezierPath bezierPath];
    styleRateLine(path, self.upload);
    CGFloat y = NSMidY(self.bounds);
    [path moveToPoint:NSMakePoint(1,y)];
    [path lineToPoint:NSMakePoint(NSWidth(self.bounds)-1,y)];
    [path stroke];
}
@end

@interface RateGraph : NSView
@property NSArray<NSArray *> *points;
@end
@implementation RateGraph
- (void)drawRect:(NSRect)rect {
    CGFloat width = NSWidth(self.bounds), height = NSHeight(self.bounds);
    NSDictionary *axisStyle = @{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular],
                                NSForegroundColorAttributeName:[NSColor.labelColor colorWithAlphaComponent:0.78]};
    double ceiling = ratePlotLimit(self.points);
    NSString *maximum = speed(ceiling);
    NSString *zero = @"0";
    NSString *present = @"现在";
    const CGFloat bottom = 16, top = height - 7;
    const CGFloat right = width - MAX(63, ceil([maximum sizeWithAttributes:axisStyle].width) + 9);
    [maximum drawAtPoint:NSMakePoint(width - [maximum sizeWithAttributes:axisStyle].width, top - 6) withAttributes:axisStyle];
    [zero drawAtPoint:NSMakePoint(width - [zero sizeWithAttributes:axisStyle].width, bottom - 6) withAttributes:axisStyle];
    [@"60 秒前" drawAtPoint:NSMakePoint(0,0) withAttributes:axisStyle];
    [present drawAtPoint:NSMakePoint(right - [present sizeWithAttributes:axisStyle].width,0) withAttributes:axisStyle];

    [NSColor.separatorColor setStroke];
    for (NSInteger line = 0; line < 3; line++) {
        CGFloat y = bottom + (top - bottom) * line / 2;
        [NSBezierPath strokeLineFromPoint:NSMakePoint(0,y) toPoint:NSMakePoint(right,y)];
    }
    double last = [self.points.lastObject.firstObject doubleValue];
    for (NSUInteger series = 1; series <= 2; series++) {
        NSBezierPath *path = [NSBezierPath bezierPath];
        styleRateLine(path, series == 2);
        BOOL connected = NO;
        for (NSArray *point in self.points) {
            if (point.count != 3) { connected = NO; continue; }
            NSPoint p = NSMakePoint(1 + (right - 2) * (1 - (last - [point[0] doubleValue]) / rateHistoryDuration),
                                    bottom + (top - bottom) * [point[series] doubleValue] / ceiling);
            if (connected) [path lineToPoint:p]; else [path moveToPoint:p];
            connected = YES;
        }
        [path stroke];
    }
}
@end

@interface UsageBarView : NSView
@property(nonatomic) double fraction;
@property CGFloat trailingInset;
@property BOOL showsTrack;
@end

@implementation UsageBarView
- (void)setFraction:(double)fraction {
    _fraction = MIN(1, MAX(0, fraction));
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    NSRect bar = NSInsetRect(self.bounds,0,1);
    bar.size.width -= self.trailingInset;
    CGFloat filledWidth = NSWidth(bar) * self.fraction;
    if (filledWidth < 1) return;
    CGFloat radius = MIN(3, NSHeight(bar) / 2);
    if (self.showsTrack) {
        [[NSColor.labelColor colorWithAlphaComponent:0.10] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:radius yRadius:radius] fill];
    }
    bar.size.width = filledWidth;
    [[NSColor.systemBlueColor colorWithAlphaComponent:(self.showsTrack ? 0.60 : 0.28)] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:radius yRadius:radius] fill];
}
@end

static NSColor *cpuLoadColor(NSInteger percent) {
    if (percent >= 80) return NSColor.systemRedColor;
    if (percent >= 50) return NSColor.systemOrangeColor;
    return NSColor.systemGreenColor;
}

@interface CPUResourceBar : NSView
@property(nonatomic, readonly) NSNumber *fraction;
@property(nonatomic, readonly) NSColor *fillColor;
- (void)updateFraction:(NSNumber *)fraction fillColor:(NSColor *)color;
@end

@implementation CPUResourceBar
- (void)updateFraction:(NSNumber *)fraction fillColor:(NSColor *)color {
    _fraction = fraction;
    _fillColor = color;
    [self setNeedsDisplay:YES];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    if (!self.fraction) return;
    const CGFloat length = 104, height = 6;
    NSRect track = NSMakeRect(NSMaxX(self.bounds)-length-2,NSMidY(self.bounds)-height/2,length,height);
    [[NSColor.labelColor colorWithAlphaComponent:0.12] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:3 yRadius:3] fill];
    track.size.width *= MIN(1, MAX(0, self.fraction.doubleValue));
    if (NSWidth(track) <= 0) return;
    [self.fillColor setFill];
    CGFloat radius = MIN(3, NSWidth(track)/2);
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:radius yRadius:radius] fill];
}
@end

static NSColor *cpuTemperatureColor(NSInteger degrees) {
    if (degrees >= 60 && degrees < 75) {
        return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
            BOOL dark = [[appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua,
                NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];
            return dark ? NSColor.systemYellowColor :
                [NSColor colorWithSRGBRed:0.32 green:0.28 blue:0 alpha:1];
        }];
    }
    NSColor *base = cpuLoadColor(degrees >= 75 ? 80 : 0);
    NSColor *tint = degrees >= 75 ? NSColor.systemOrangeColor : NSColor.systemTealColor;
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        __block NSColor *color;
        [appearance performAsCurrentDrawingAppearance:^{
            NSColor *resolvedBase = [base colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            NSColor *resolvedTint = [tint colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            color = [resolvedBase blendedColorWithFraction:0.22 ofColor:resolvedTint] ?: base;
        }];
        return color;
    }];
}

@interface PanelSegmentedControl ()
@property NSTimer *selectionAnimation;
@property CGFloat displayedSegment;
@property NSInteger visualSegment;
- (NSRect)segmentRect:(NSInteger)segment inBounds:(NSRect)bounds;
@end

@interface PanelSegmentedCell : NSSegmentedCell
@end

@implementation PanelSegmentedCell
- (void)drawWithFrame:(NSRect)frame inView:(NSView *)view {
    NSRect track = NSInsetRect(frame, 2, 2);
    [[NSColor.labelColor colorWithAlphaComponent:0.075] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:8 yRadius:8] fill];

    BOOL dark = [[view.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];
    PanelSegmentedControl *control = (PanelSegmentedControl *)view;
    CGFloat segmentWidth = NSWidth(track) / self.segmentCount;
    BOOL animatesSelection = control.reselectableSegment != NSNotFound;
    NSInteger selection = animatesSelection ? control.visualSegment : self.selectedSegment;
    if (selection >= 0) {
        CGFloat position = animatesSelection ? control.displayedSegment : selection;
        NSRect plate = NSOffsetRect([control segmentRect:0 inBounds:frame], segmentWidth * position, 0);
        [[NSColor.whiteColor colorWithAlphaComponent:dark ? 0.14 : 0.32] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(plate,2,2) xRadius:6 yRadius:6] fill];
    }
    for (NSInteger i = 0; i < self.segmentCount; i++) {
        NSRect segment = [control segmentRect:i inBounds:frame];
        BOOL selected = i == selection;
        NSString *title = [self labelForSegment:i];
        NSDictionary *attributes = @{
            NSFontAttributeName:[NSFont systemFontOfSize:13 weight:selected ? NSFontWeightSemibold : NSFontWeightRegular],
            NSForegroundColorAttributeName:NSColor.labelColor
        };
        NSSize textSize = [title sizeWithAttributes:attributes];
        [title drawAtPoint:NSMakePoint(
            round(NSMidX(segment) - textSize.width / 2),
            round(NSMidY(segment) - textSize.height / 2)) withAttributes:attributes];
    }
}
@end

@implementation PanelSegmentedControl
- (instancetype)initWithFrame:(NSRect)frame labels:(NSArray<NSString *> *)labels target:(id)target action:(SEL)action {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.cell = [PanelSegmentedCell new];
    self.segmentCount = labels.count;
    self.reselectableSegment = NSNotFound;
    for (NSInteger i = 0; i < (NSInteger)labels.count; i++) [self setLabel:labels[i] forSegment:i];
    self.trackingMode = NSSegmentSwitchTrackingSelectOne;
    self.segmentDistribution = NSSegmentDistributionFillEqually;
    self.target = target;
    self.action = action;
    return self;
}
- (NSRect)segmentRect:(NSInteger)segment inBounds:(NSRect)bounds {
    NSRect track = NSInsetRect(bounds,2,2);
    CGFloat width = NSWidth(track) / self.segmentCount;
    return NSMakeRect(NSMinX(track) + width * segment,NSMinY(track),width,NSHeight(track));
}
- (void)setSelectedSegment:(NSInteger)selectedSegment {
    [super setSelectedSegment:selectedSegment];
    if (self.reselectableSegment != NSNotFound) [self updateDisplayedSelection];
}
- (void)setShowsReselectablePreview:(BOOL)showsReselectablePreview {
    _showsReselectablePreview = showsReselectablePreview;
    [self updateDisplayedSelection];
}
- (void)updateDisplayedSelection {
    NSInteger target = self.showsReselectablePreview ? self.reselectableSegment : self.selectedSegment;
    if (target == self.visualSegment) return;
    NSInteger previous = self.visualSegment;
    self.visualSegment = target;
    [self.selectionAnimation invalidate];
    self.selectionAnimation = nil;
    [self setNeedsDisplay:YES];
    if (target < 0 || previous < 0 || !self.window.visible ||
        NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        self.displayedSegment = target;
        return;
    }
    CGFloat from = self.displayedSegment;
    double started = now();
    __weak PanelSegmentedControl *weakSelf = self;
    self.selectionAnimation = [NSTimer timerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *timer) {
        PanelSegmentedControl *control = weakSelf;
        double progress = MIN(1, (now() - started) / 0.18);
        control.displayedSegment = target + (from - target) * pow(1 - progress,3);
        [control setNeedsDisplay:YES];
        if (progress >= 1 || !control) {
            [timer invalidate];
            control.selectionAnimation = nil;
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:self.selectionAnimation forMode:NSRunLoopCommonModes];
}
- (void)mouseDown:(NSEvent *)event {
    if (!self.enabled) return;
    NSEvent *release = [self.window nextEventMatchingMask:NSEventMaskLeftMouseUp];
    if (!release) return;
    NSPoint point = [self convertPoint:release.locationInWindow fromView:nil];
    if (!NSPointInRect(point,self.bounds)) return;
    NSInteger segment = (NSInteger)((point.x - NSMinX(self.bounds)) / NSWidth(self.bounds) * self.segmentCount);
    if (![self isEnabledForSegment:segment]) return;
    if (segment == self.selectedSegment && segment != self.reselectableSegment) return;
    self.selectedSegment = segment;
    [self setNeedsDisplay:YES];
    [self sendAction:self.action to:self.target];
}
@end

typedef NS_ENUM(NSUInteger, MonitorPage) {
    MonitorPageClosed,
    MonitorPageOverview,
    MonitorPageAppMemory,
    MonitorPageHardware
};

@interface Monitor ()
@property NSView *summary;
@property HardwareDetailsView *hardwareDetails;
@property NSView *ranking;
@property NSSegmentedControl *tabs;
@property NSTextField *cpu;
@property NSTextField *cpuTemperature;
@property CPUResourceBar *cpuTemperatureBar;
@property CPUResourceBar *cpuBar;
@property NSTextField *memory;
@property NSTextField *disk;
@property NSTextField *memoryContext;
@property NSTextField *diskContext;
@property UsageBarView *memoryBar;
@property UsageBarView *diskBar;
@property NSTextField *pressure;
@property NSTextField *down;
@property NSTextField *up;
@property NSTextField *rankStatus;
@property NSArray<UsageBarView *> *rows;
@property RateGraph *graph;
@property NSTimer *timer;
@property dispatch_source_t pressureSource;
@property dispatch_queue_t queue;
@property SampleSession *session;
@property BOOL running;
@property MonitorPage page;
@property NSMutableArray<NSArray *> *history;
@end

@implementation Monitor
- (instancetype)initWithFrame:(NSRect)frame inView:(NSView *)parent {
    if (!(self = [super init])) return nil;
    self.queue = dispatch_queue_create("org.caffeinebar.macos.monitor", DISPATCH_QUEUE_SERIAL);
    NSView *container = [[NSView alloc] initWithFrame:frame];
    [parent addSubview:container];
    CGFloat width = NSWidth(frame), height = NSHeight(frame);
    self.tabs = [[PanelSegmentedControl alloc] initWithFrame:NSMakeRect(0,height-28,width,28)
        labels:@[@"系统概览", @"应用内存"] target:self action:@selector(changeTab:)];
    self.tabs.selectedSegment = 0;
    self.summary = [[NSView alloc] initWithFrame:NSMakeRect(0,0,width,height-37)];
    self.ranking = [[NSView alloc] initWithFrame:self.summary.frame];
    [container addSubview:self.summary];
    [container addSubview:self.ranking];
    [container addSubview:self.tabs];
    self.ranking.hidden = YES;
    CGFloat top = NSHeight(self.summary.bounds);
    NSTextField *resources = label(self.summary, NSMakeRect(0,top-23,140,20),13,NO);
    resources.stringValue = @"系统资源";
    resources.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    NSButton *details = [NSButton buttonWithTitle:@"硬件详情" target:self action:@selector(showHardware:)];
    details.bordered = NO;
    details.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    details.contentTintColor = NSColor.controlAccentColor;
    details.image = [NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil];
    details.imagePosition = NSImageTrailing;
    [details sizeToFit];
    [details setFrameOrigin:NSMakePoint(width - NSWidth(details.frame), top-19)];
    [self.summary addSubview:details];

    NSView *cpuRow = [[NSView alloc] initWithFrame:NSMakeRect(0,top-50,width,19)];
    [self.summary addSubview:cpuRow];
    label(cpuRow, NSMakeRect(0,0,62,19),13,NO).stringValue = @"CPU";
    NSFont *readingFont = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
    self.cpu = label(cpuRow, NSMakeRect(0,0,0,19),13,NO);
    self.cpu.font = readingFont;
    self.cpu.alignment = NSTextAlignmentRight;
    self.cpu.stringValue = @"100%";
    CGFloat percentWidth = ceil(NSWidth([self.cpu frameForAlignmentRect:(NSRect){NSZeroPoint, self.cpu.intrinsicContentSize}]));
    self.cpu.frame = NSMakeRect(width-percentWidth,0,percentWidth,19);
    self.cpu.stringValue = @"—";

    const CGFloat loadWidth = 106, loadGap = 5;
    CGFloat loadX = NSMinX(self.cpu.frame) - loadGap - loadWidth;
    self.cpuBar = [[CPUResourceBar alloc] initWithFrame:NSMakeRect(loadX,0,loadWidth,19)];
    [self.cpuBar setAccessibilityElement:NO];
    [cpuRow addSubview:self.cpuBar];

    const CGFloat temperatureX = 57, temperatureWidth = 58;
    self.cpuTemperatureBar = [[CPUResourceBar alloc] initWithFrame:NSMakeRect(temperatureX,0,loadWidth,19)];
    [self.cpuTemperatureBar setAccessibilityElement:NO];
    [cpuRow addSubview:self.cpuTemperatureBar];
    self.cpuTemperature = label(cpuRow,
        NSMakeRect(NSMaxX(self.cpuTemperatureBar.frame)+loadGap,0,temperatureWidth,19),13,NO);
    self.cpuTemperature.font = readingFont;
    self.cpuTemperature.toolTip = @"CPU 芯片热点温度";
    self.cpuTemperature.hidden = !supportsCPUTemperature();
    self.cpuTemperatureBar.hidden = self.cpuTemperature.hidden;
    [self showCPUTemperature:nil];

    NSArray *names = @[@"内存", @"启动磁盘"];
    NSMutableArray *values = [NSMutableArray array], *contexts = [NSMutableArray array];
    for (NSInteger i=0; i<2; i++) {
        CGFloat y = top - 74 - i*24;
        NSView *nameGroup = [[NSView alloc] initWithFrame:NSMakeRect(0,0,100,19)];
        label(nameGroup, NSMakeRect(0,0,62,19),13,NO).stringValue = names[i];
        if (i == 0) {
            self.pressure = label(nameGroup, NSMakeRect(34,1,66,17),11,NO);
            self.pressure.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
            self.pressure.toolTip = @"macOS 报告可用内存吃紧";
            self.pressure.hidden = YES;
        }
        NSTextField *value = [NSTextField labelWithString:@""];
        value.alignment = NSTextAlignmentRight;
        value.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
        value.lineBreakMode = NSLineBreakByTruncatingTail;
        NSTextField *context = [NSTextField labelWithString:@""];
        context.alignment = NSTextAlignmentRight;
        context.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
        context.textColor = NSColor.labelColor;
        context.lineBreakMode = NSLineBreakByTruncatingTail;
        NSStackView *row = [NSStackView stackViewWithViews:@[nameGroup, value, context]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeCenterY;
        row.spacing = 10;
        row.frame = NSMakeRect(0,y,width,19);
        [NSLayoutConstraint activateConstraints:@[
            [nameGroup.widthAnchor constraintEqualToConstant:100],
            [nameGroup.heightAnchor constraintEqualToConstant:19],
            [value.widthAnchor constraintEqualToConstant:111],
            [context.widthAnchor constraintEqualToConstant:width - 231]
        ]];
        UsageBarView *bar = [[UsageBarView alloc] initWithFrame:NSMakeRect(0,y-5,width,5)];
        bar.showsTrack = YES;
        [bar setAccessibilityElement:NO];
        [self.summary addSubview:bar];
        if (i == 0) self.memoryBar = bar; else self.diskBar = bar;
        [self.summary addSubview:row];
        [values addObject:value];
        [contexts addObject:context];
    }
    self.memory = values[0]; self.disk = values[1];
    self.memoryContext = contexts[0]; self.diskContext = contexts[1];
    NSBox *networkRule = [[NSBox alloc] initWithFrame:NSMakeRect(0,100,width,1)];
    networkRule.boxType = NSBoxSeparator;
    [self.summary addSubview:networkRule];

    NSTextField *networkTitle = label(self.summary, NSMakeRect(0,77,width,20),13,NO);
    networkTitle.stringValue = @"网络 · 最近 60 秒";
    networkTitle.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    NSMutableArray *rates = [NSMutableArray array];
    for (NSInteger i=0; i<2; i++) {
        CGFloat x = i * width / 2;
        RateLegendMark *mark = [[RateLegendMark alloc] initWithFrame:NSMakeRect(x,57,18,19)];
        mark.upload = i == 1;
        [self.summary addSubview:mark];
        NSTextField *rate = label(self.summary, NSMakeRect(x+24,57,width/2-24,19),12,NO);
        rate.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
        [rates addObject:rate];
    }
    self.down = rates[0]; self.up = rates[1];
    self.graph = [[RateGraph alloc] initWithFrame:NSMakeRect(1,0,width-2,53)];
    [self.summary addSubview:self.graph];

    NSTextField *rankTitle = label(self.ranking, NSMakeRect(0,top-23,width,20),13,NO);
    rankTitle.stringValue = @"主进程内存排行";
    rankTitle.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    self.rankStatus = label(self.ranking, NSMakeRect(0,top-52,width,19),12,YES);
    NSMutableArray *rows = [NSMutableArray array];
    for (NSInteger i=0; i<5; i++) {
        UsageBarView *row = [[UsageBarView alloc] initWithFrame:NSMakeRect(0,top-57-i*37,width,31)];
        row.trailingInset = 104;
        [self.ranking addSubview:row];
        NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(8,5,21,21)];
        [row addSubview:icon];
        label(row, NSMakeRect(38,5,width-153,20),13,NO);
        NSTextField *amount = label(row, NSMakeRect(width-104,5,96,20),13,NO);
        amount.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
        amount.alignment = NSTextAlignmentRight;
        [rows addObject:row];
    }
    self.rows = rows;
    return self;
}
- (void)showHardware:(id)sender {
    if (!self.hardwareDetails) {
        NSView *container = self.summary.superview;
        self.hardwareDetails = [[HardwareDetailsView alloc] initWithFrame:container.bounds
            backTarget:self action:@selector(hideHardware:)];
        [container addSubview:self.hardwareDetails];
    }
    self.summary.hidden = self.ranking.hidden = self.tabs.hidden = YES;
    self.hardwareDetails.hidden = NO;
    [self updateSampling];
}
- (void)hideHardware:(id)sender {
    self.hardwareDetails.hidden = YES;
    self.tabs.hidden = NO;
    [self changeTab:nil];
}
- (void)changeTab:(id)sender {
    self.summary.hidden = self.tabs.selectedSegment == 1;
    self.ranking.hidden = !self.summary.hidden;
    [self updateSampling];
}
- (void)start {
    if (self.running) return;
    self.running = YES;
    if (!self.history) self.history = [NSMutableArray array];
    self.graph.points = self.history;
    [self updateSampling];
}
- (void)updateSampling {
    MonitorPage next = MonitorPageClosed;
    if (self.running) {
        next = self.tabs.hidden ? MonitorPageHardware :
            self.tabs.selectedSegment == 1 ? MonitorPageAppMemory : MonitorPageOverview;
    }
    if (next == self.page) return;
    [self.timer invalidate];
    self.timer = nil;
    self.session.cancelled = YES;
    self.session = nil;
    if (self.pressureSource) dispatch_source_cancel(self.pressureSource);
    self.pressureSource = nil;
    if (self.page == MonitorPageHardware) [self.hardwareDetails cancelRefresh];
    self.page = next;
    if (next == MonitorPageClosed) return;
    if (next == MonitorPageHardware) {
        [self.hardwareDetails refresh];
        return;
    }

    self.session = [SampleSession new];
    if (next == MonitorPageOverview) {
        self.session.readsTemperature = !self.cpuTemperature.hidden;
        [self prepareOverview];
    } else [self showApps:nil icons:nil];
    NSTimeInterval interval = next == MonitorPageOverview ? 1 : 5;
    __weak Monitor *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:interval repeats:YES block:^(NSTimer *timer) {
        [weakSelf sample];
    }];
    self.timer.tolerance = 0.05;
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self sample];
}
- (void)prepareOverview {
    [self.graph setNeedsDisplay:YES];
    self.cpu.stringValue = self.memory.stringValue = self.disk.stringValue = @"—";
    [self showCPUTemperature:nil];
    [self.cpuBar updateFraction:nil fillColor:nil];
    [self showMemoryPressure:0];
    self.memoryContext.stringValue = self.diskContext.stringValue = @"";
    self.memoryBar.fraction = self.diskBar.fraction = 0;
    self.down.stringValue = @"下载  等待采样";
    self.up.stringValue = @"上传  等待采样";
    self.pressureSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue());
    dispatch_source_t source = self.pressureSource;
    __weak Monitor *weakSelf = self;
    __weak id weakSource = source;
    dispatch_source_set_event_handler(source, ^{
        Monitor *monitor = weakSelf;
        dispatch_source_t current = weakSource;
        if (!current || monitor.pressureSource != current) return;
        [monitor showMemoryPressure:dispatch_source_get_data(current)];
    });
    dispatch_resume(source);
}
- (void)showMemoryPressure:(unsigned long)event {
    BOOL critical = (event & DISPATCH_MEMORYPRESSURE_CRITICAL) != 0;
    BOOL warning = (event & DISPATCH_MEMORYPRESSURE_WARN) != 0;
    self.pressure.hidden = !critical && !warning;
    self.pressure.stringValue = critical ? @"压力严重" : warning ? @"压力偏高" : @"";
    self.pressure.textColor = critical ? NSColor.systemRedColor : NSColor.labelColor;
}
- (void)pause {
    self.running = NO;
    [self updateSampling];
}
- (void)restartAfterWake {
    if (!self.running) return;
    [self pause];
    self.history = nil;
    self.graph.points = nil;
    [self start];
}
- (void)stop {
    [self pause];
    self.history = nil;
    self.graph.points = nil;
    if (self.hardwareDetails && !self.hardwareDetails.hidden) [self hideHardware:nil];
}
- (void)sample {
    SampleSession *session = self.session;
    if (!session || session.busy) return;
    session.busy = YES;
    BOOL readingApps = self.page == MonitorPageAppMemory;
    NSArray *apps = nil;
    if (readingApps) {
        NSPredicate *regular = [NSPredicate predicateWithBlock:^BOOL(NSRunningApplication *app, NSDictionary *bindings) {
            return app.activationPolicy == NSApplicationActivationPolicyRegular && !app.terminated;
        }];
        apps = [NSWorkspace.sharedWorkspace.runningApplications filteredArrayUsingPredicate:regular];
    }
    dispatch_async(self.queue, ^{
        if (session.cancelled) return;
        NSDictionary *values = readingApps ? nil : overview(session);
        NSArray *ranking = readingApps ? appMemory(apps) : nil;
        NSDictionary *icons = session.cancelled ? nil : rankingIcons(ranking);
        dispatch_async(dispatch_get_main_queue(), ^{
            session.busy = NO;
            if (self.session != session) return;
            if (readingApps) [self showApps:ranking icons:icons];
            else [self showOverview:values];
        });
    });
}
- (void)showCPUTemperature:(NSNumber *)temperature {
    NSNumber *degrees = temperature ? @(lround(temperature.doubleValue)) : nil;
    self.cpuTemperature.stringValue = degrees ? [NSString stringWithFormat:@"%@ °C", degrees] : @"—";
    // Preserve the 30–100 °C scale. The shared renderer clamps readings at both endpoints.
    NSNumber *fraction = degrees ? @((degrees.doubleValue - 30) / (100 - 30)) : nil;
    [self.cpuTemperatureBar updateFraction:fraction
        fillColor:degrees ? cpuTemperatureColor(degrees.integerValue) : nil];
}
- (void)showOverview:(NSDictionary *)values {
    NSNumber *cpu = values[@"cpu"];
    NSInteger percent = lround(cpu.doubleValue * 100);
    [self.cpuBar updateFraction:cpu fillColor:cpuLoadColor(percent)];
    self.cpu.stringValue = cpu ? [NSString stringWithFormat:@"%ld%%", (long)percent] : @"—";
    id temperature = values[@"cpuTemperature"];
    if (temperature) [self showCPUTemperature:temperature == NSNull.null ? nil : temperature];
    NSArray *mem = values[@"memory"], *disk = values[@"disk"];
    double memoryTotal = [mem[1] doubleValue], diskTotal = [disk[1] doubleValue];
    double memoryUsed = [mem[0] doubleValue], diskAvailable = [disk[0] doubleValue];
    double memoryFraction = memoryTotal > 0 ? memoryUsed / memoryTotal : 0;
    double diskFraction = diskTotal > 0 ? (diskTotal - diskAvailable) / diskTotal : 0;
    self.memoryBar.fraction = memoryFraction;
    self.diskBar.fraction = diskFraction;
    self.memory.stringValue = memoryTotal > 0 ? [NSString stringWithFormat:@"已用 %.1f GiB",
        memoryUsed / 1073741824.0] : @"—";
    self.memoryContext.stringValue = memoryTotal > 0 ? [NSString stringWithFormat:@"总量 %.1f GiB · 已用 %.0f%%",
        memoryTotal / 1073741824.0, 100 * memoryFraction] : @"";
    self.disk.stringValue = diskTotal > 0 ? [@"可用 " stringByAppendingString:capacity(diskAvailable)] : @"—";
    self.diskContext.stringValue = diskTotal > 0 ? [NSString stringWithFormat:@"总量 %@ · 已占 %.0f%%",
        capacity(diskTotal), 100 * diskFraction] : @"";
    NSArray *rate = values[@"rates"];
    self.down.stringValue = rate ? [@"下载  " stringByAppendingString:speed([rate[0] doubleValue])] : @"下载  等待采样";
    self.up.stringValue = rate ? [@"上传  " stringByAppendingString:speed([rate[1] doubleValue])] : @"上传  等待采样";
    NSNumber *time = values[@"time"];
    [self.history addObject:rate ? [@[time] arrayByAddingObjectsFromArray:rate] : @[time]];
    while (self.history.count && time.doubleValue - [self.history.firstObject.firstObject doubleValue] > rateHistoryDuration) {
        [self.history removeObjectAtIndex:0];
    }
    [self.graph setNeedsDisplay:YES];
}
- (void)showApps:(NSArray *)apps icons:(NSDictionary<NSString *, NSData *> *)icons {
    self.rankStatus.hidden = apps.count > 0;
    self.rankStatus.stringValue = apps ? @"暂无可读数据" : @"正在采样…";
    double scale = roundedScale(MAX(1e9, [apps.firstObject[@"bytes"] doubleValue]));
    for (NSUInteger i=0; i<self.rows.count; i++) {
        UsageBarView *row = self.rows[i];
        NSTextField *name = (NSTextField *)row.subviews[1];
        row.hidden = i >= apps.count;
        if (row.hidden) {
            name.toolTip = nil;
            continue;
        }
        NSRunningApplication *app = apps[i][@"app"];
        double bytes = [apps[i][@"bytes"] doubleValue];
        row.fraction = bytes / scale;
        NSString *path = app.bundleURL.path;
        NSData *data = path ? icons[path] : nil;
        NSImage *image = data ? [[NSImage alloc] initWithData:data] : nil;
        ((NSImageView *)row.subviews[0]).image = image ?: app.icon;
        name.stringValue = app.localizedName ?: app.bundleIdentifier ?: @"应用";
        CGFloat available = NSWidth([name.cell drawingRectForBounds:name.bounds]);
        name.toolTip = name.attributedStringValue.size.width > available ? name.stringValue : nil;
        ((NSTextField *)row.subviews[2]).stringValue = bytes >= 1e9 ? capacity(bytes) :
            [NSString stringWithFormat:@"%.0f MB", bytes / 1e6];
    }
}
@end
