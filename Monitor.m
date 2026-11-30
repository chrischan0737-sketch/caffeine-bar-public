#import "Monitor.h"
#import <SystemConfiguration/SystemConfiguration.h>
#import <mach/mach.h>
#import <libproc.h>
#import <sys/mount.h>
#import <sys/sysctl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <net/if_mib.h>
#import <netdb.h>
#import <unistd.h>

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
        struct statfs fs;
        const char *path = access("/System/Volumes/Data", F_OK) == 0 ? "/System/Volumes/Data" : "/";
        if (statfs(path, &fs) == 0 && fs.f_blocks) {
            session.disk = @[@(MIN(fs.f_bavail, fs.f_blocks) * fs.f_bsize), @(fs.f_blocks * fs.f_bsize)];
        } else session.disk = nil;
        session.diskTime = time;
    }
    if (session.disk) values[@"disk"] = session.disk;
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

static double ratePlotLimit(NSArray<NSArray *> *points) {
    double peak = 1000;
    for (NSArray *point in points) {
        if (point.count == 3) peak = MAX(peak, MAX([point[1] doubleValue], [point[2] doubleValue]));
    }
    double base = pow(10, floor(log10(peak)));
    double ratio = peak / base;
    return base * (ratio <= 1 ? 1 : ratio <= 2 ? 2 : ratio <= 5 ? 5 : 10);
}

@interface RateGraph : NSView
@property NSArray<NSArray *> *points;
@end
@implementation RateGraph
- (void)drawRect:(NSRect)rect {
    CGFloat width = NSWidth(self.bounds), height = NSHeight(self.bounds);
    NSDictionary *axisStyle = @{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightRegular],
                                NSForegroundColorAttributeName:NSColor.secondaryLabelColor};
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
    NSArray *colors = @[NSColor.systemBlueColor, NSColor.systemOrangeColor];
    for (NSUInteger series = 1; series <= 2; series++) {
        [colors[series - 1] setStroke];
        NSBezierPath *path = [NSBezierPath bezierPath];
        path.lineWidth = 1.7;
        path.lineJoinStyle = NSLineJoinStyleRound;
        if (series == 2) {
            CGFloat dash[] = {3, 2};
            [path setLineDash:dash count:2 phase:0];
        }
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

@interface Monitor ()
@property NSView *summary;
@property NSView *ranking;
@property NSSegmentedControl *tabs;
@property NSTextField *cpu;
@property NSTextField *memory;
@property NSTextField *disk;
@property NSTextField *pressure;
@property NSTextField *down;
@property NSTextField *up;
@property NSTextField *rankTitle;
@property NSArray<NSView *> *rows;
@property RateGraph *graph;
@property NSTimer *timer;
@property dispatch_source_t pressureSource;
@property dispatch_queue_t queue;
@property SampleSession *session;
@property BOOL busy;
@property double nextRank;
@property NSMutableArray<NSArray *> *history;
@end

@implementation Monitor
- (instancetype)initWithFrame:(NSRect)frame inView:(NSView *)parent {
    if (!(self = [super init])) return nil;
    self.queue = dispatch_queue_create("org.caffeinebar.macos.monitor", DISPATCH_QUEUE_SERIAL);
    NSView *container = [[NSView alloc] initWithFrame:frame];
    [parent addSubview:container];
    CGFloat width = NSWidth(frame), height = NSHeight(frame);
    self.tabs = [NSSegmentedControl segmentedControlWithLabels:@[@"系统概览", @"应用内存"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(changeTab:)];
    self.tabs.frame = NSMakeRect(0,height-28,width,28);
    self.tabs.segmentDistribution = NSSegmentDistributionFillEqually;
    self.tabs.selectedSegment = 0;
    self.summary = [[NSView alloc] initWithFrame:NSMakeRect(0,0,width,height-37)];
    self.ranking = [[NSView alloc] initWithFrame:self.summary.frame];
    [container addSubview:self.summary];
    [container addSubview:self.ranking];
    [container addSubview:self.tabs];
    self.ranking.hidden = YES;
    CGFloat top = NSHeight(self.summary.bounds);
    NSArray *names = @[@"CPU", @"内存", @"启动磁盘"];
    NSMutableArray *fields = [NSMutableArray array];
    for (NSInteger i=0; i<3; i++) {
        CGFloat y = top - 23 - i*27;
        label(self.summary, NSMakeRect(0,y,85,19),13,NO).stringValue = names[i];
        NSTextField *value = label(self.summary, NSMakeRect(87,y,width-87,19),13,NO);
        value.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
        value.alignment = NSTextAlignmentRight;
        [fields addObject:value];
    }
    self.cpu = fields[0]; self.memory = fields[1]; self.disk = fields[2];
    self.pressure = label(self.summary, NSMakeRect(0,top-100,width,17),11,YES);
    label(self.summary, NSMakeRect(0,83,width,20),13,NO).stringValue = @"网络 · 最近 60 秒";
    self.down = label(self.summary, NSMakeRect(0,62,width/2,19),12,NO);
    self.up = label(self.summary, NSMakeRect(width/2,62,width/2,19),12,NO);
    self.up.alignment = NSTextAlignmentRight;
    self.down.toolTip = @"蓝色实线";
    self.up.toolTip = @"橙色虚线";
    self.graph = [[RateGraph alloc] initWithFrame:NSMakeRect(1,1,width-2,57)];
    [self.summary addSubview:self.graph];

    self.rankTitle = label(self.ranking, NSMakeRect(0,top-23,width,19),12,YES);
    NSMutableArray *rows = [NSMutableArray array];
    for (NSInteger i=0; i<5; i++) {
        NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0,top-53-i*32,width,31)];
        [self.ranking addSubview:row];
        NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(0,4,22,22)];
        [row addSubview:icon];
        label(row, NSMakeRect(30,12,width-130,18),13,NO);
        NSTextField *amount = label(row, NSMakeRect(width-100,12,100,18),12,YES);
        amount.alignment = NSTextAlignmentRight;
        NSProgressIndicator *bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(30,1,width-30,7)];
        bar.indeterminate = NO;
        bar.controlSize = NSControlSizeSmall;
        bar.maxValue = 1;
        [row addSubview:bar];
        [rows addObject:row];
    }
    self.rows = rows;
    return self;
}
- (void)changeTab:(id)sender {
    self.summary.hidden = self.tabs.selectedSegment == 1;
    self.ranking.hidden = !self.summary.hidden;
}
- (void)start {
    if (self.timer) return;
    self.session = [SampleSession new];
    __weak Monitor *weakSelf = self;
    self.nextRank = 0;
    [self prepareOverview];
    [self showApps:nil];
    self.timer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer){ [weakSelf sample]; }];
    self.timer.tolerance = 0.05;
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self sample];
}
- (void)prepareOverview {
    self.history = [NSMutableArray array];
    self.graph.points = self.history;
    [self.graph setNeedsDisplay:YES];
    self.cpu.stringValue = self.memory.stringValue = self.disk.stringValue = @"—";
    self.pressure.stringValue = @"内存压力 · 暂无系统通知";
    self.down.stringValue = @"↓ 下载 —";
    self.up.stringValue = @"↑ 上传 —";
    self.pressureSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue());
    dispatch_source_t source = self.pressureSource;
    __weak Monitor *weakSelf = self;
    __weak id weakSource = source;
    dispatch_source_set_event_handler(source, ^{
        Monitor *monitor = weakSelf;
        dispatch_source_t current = weakSource;
        if (!current || monitor.pressureSource != current) return;
        unsigned long event = dispatch_source_get_data(current);
        NSString *status = event & DISPATCH_MEMORYPRESSURE_CRITICAL ? @"严重" :
                           event & DISPATCH_MEMORYPRESSURE_WARN ? @"较高" : @"正常";
        monitor.pressure.stringValue = [@"内存压力 · " stringByAppendingString:status];
    });
    dispatch_resume(source);
}
- (void)stop {
    [self.timer invalidate];
    self.timer = nil;
    self.session = nil;
    self.history = nil;
    self.graph.points = nil;
    if (self.pressureSource) dispatch_source_cancel(self.pressureSource);
    self.pressureSource = nil;
}
- (void)sample {
    SampleSession *session = self.session;
    if (!session || self.busy) return;
    self.busy = YES;
    NSArray *apps = nil;
    if (!self.ranking.hidden && now() >= self.nextRank) {
        self.nextRank = now() + 5;
        NSPredicate *regular = [NSPredicate predicateWithBlock:^BOOL(NSRunningApplication *app, NSDictionary *bindings) {
            return app.activationPolicy == NSApplicationActivationPolicyRegular && !app.terminated;
        }];
        apps = [NSWorkspace.sharedWorkspace.runningApplications filteredArrayUsingPredicate:regular];
    }
    dispatch_async(self.queue, ^{
        NSDictionary *values = overview(session);
        NSArray *ranking = apps ? appMemory(apps) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (self.session != session) { [self sample]; return; }
            [self showOverview:values];
            if (ranking) [self showApps:ranking];
        });
    });
}
- (void)showOverview:(NSDictionary *)values {
    NSNumber *cpu = values[@"cpu"];
    self.cpu.stringValue = cpu ? [NSString stringWithFormat:@"%.0f%%", cpu.doubleValue * 100] : @"—";
    NSArray *mem = values[@"memory"], *disk = values[@"disk"];
    self.memory.stringValue = mem ? [NSString stringWithFormat:@"%.1f / %.1f GiB · %.0f%%",
        [mem[0] doubleValue] / 1073741824.0, [mem[1] doubleValue] / 1073741824.0, 100 * [mem[0] doubleValue] / [mem[1] doubleValue]] : @"—";
    self.disk.stringValue = disk ? [NSString stringWithFormat:@"可用 %@ / %@ · 已占 %.0f%%",
        capacity([disk[0] doubleValue]), capacity([disk[1] doubleValue]), 100 * (1 - [disk[0] doubleValue] / [disk[1] doubleValue])] : @"—";
    NSArray *rate = values[@"rates"];
    self.down.stringValue = rate ? [@"↓ 下载 " stringByAppendingString:speed([rate[0] doubleValue])] : @"↓ 下载 —";
    self.up.stringValue = rate ? [@"↑ 上传 " stringByAppendingString:speed([rate[1] doubleValue])] : @"↑ 上传 —";
    NSNumber *time = values[@"time"];
    [self.history addObject:rate ? [@[time] arrayByAddingObjectsFromArray:rate] : @[time]];
    while (self.history.count && time.doubleValue - [self.history.firstObject.firstObject doubleValue] > rateHistoryDuration) {
        [self.history removeObjectAtIndex:0];
    }
    [self.graph setNeedsDisplay:YES];
}
- (void)showApps:(NSArray *)apps {
    self.rankTitle.stringValue = !apps ? @"主进程内存 · 正在采样" :
        apps.count ? @"主进程内存 · 前 5 个可读应用" : @"主进程内存 · 暂无可读数据";
    double maxBytes = [apps.firstObject[@"bytes"] doubleValue];
    for (NSUInteger i=0; i<self.rows.count; i++) {
        NSView *row = self.rows[i];
        row.hidden = i >= apps.count;
        if (row.hidden) continue;
        NSRunningApplication *app = apps[i][@"app"];
        double bytes = [apps[i][@"bytes"] doubleValue];
        ((NSImageView *)row.subviews[0]).image = app.icon;
        ((NSTextField *)row.subviews[1]).stringValue = app.localizedName ?: app.bundleIdentifier ?: @"应用";
        ((NSTextField *)row.subviews[2]).stringValue = bytes >= 1e9 ? capacity(bytes) :
            [NSString stringWithFormat:@"%.0f MB", bytes / 1e6];
        ((NSProgressIndicator *)row.subviews[3]).doubleValue = bytes / maxBytes;
    }
}
@end
