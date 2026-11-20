//
//  TGHistory.m —— 温控记录的 ObjC 包装
//
#import "TGHistory.h"
#import "TGHistoryCore.h"
#import "TGConfig.h"
#import "TGLog.h"
#import <os/lock.h>
#import <sys/stat.h>   // chmod()
#import <unistd.h>     // chown()

@interface TGHistory ()
@property (atomic, readwrite) NSInteger sampleCountCache;
@end

@implementation TGHistory {
    TGHistRing _ring;
    os_unfair_lock _lock;
    double _lastSampleAt;
    int _sinceFlush;
}

+ (instancetype)shared {
    static TGHistory *inst;
    static dispatch_once_t tok;
    dispatch_once(&tok, ^{ inst = [[TGHistory alloc] init]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        tg_hist_init(&_ring);
        _lastSampleAt = 0;
        _sinceFlush = 0;
        [self loadFromDisk];
    }
    return self;
}

#pragma mark - 落盘

- (void)loadFromDisk {
    NSArray *arr = [NSArray arrayWithContentsOfFile:TG_HISTORY_PATH];
    if (![arr isKindOfClass:[NSArray class]] || arr.count == 0) return;

    os_unfair_lock_lock(&_lock);
    tg_hist_init(&_ring);
    for (NSDictionary *d in arr) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        TGHistSample s = {0};
        s.t          = [d[@"t"] longLongValue];
        s.batC       = [d[@"b"] floatValue];
        s.dieC       = [d[@"d"] floatValue];
        s.targetW    = [d[@"tw"] floatValue];
        s.actualW    = [d[@"aw"] floatValue];
        s.appliedMA  = [d[@"ma"] intValue];
        s.allowedMHz = [d[@"mhz"] intValue];
        s.charging   = [d[@"c"] boolValue] ? 1 : 0;
        s.valve      = [d[@"v"] boolValue] ? 1 : 0;
        s.tempValid  = [d[@"tv"] boolValue] ? 1 : 0;
        s.guardMask  = (uint32_t)[d[@"g"] unsignedLongValue];
        tg_hist_push(&_ring, &s);
    }
    NSInteger n = tg_hist_count(&_ring);
    os_unfair_lock_unlock(&_lock);
    TGInfo(@"温控记录已载入 %ld 条", (long)n);
}

- (void)flush {
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:TG_HISTORY_MAX_SAMPLES];

    os_unfair_lock_lock(&_lock);
    int total = tg_hist_count(&_ring);
    for (int i = 0; i < total; i++) {
        TGHistSample s;
        if (!tg_hist_at(&_ring, i, &s)) continue;
        [arr addObject:@{
            @"t":   @(s.t),
            @"b":   @(s.batC),
            @"d":   @(s.dieC),
            @"tw":  @(s.targetW),
            @"aw":  @(s.actualW),
            @"ma":  @(s.appliedMA),
            @"mhz": @(s.allowedMHz),
            @"c":   @(s.charging),
            @"v":   @(s.valve),
            @"tv":  @(s.tempValid),
            @"g":   @(s.guardMask),
        }];
    }
    _sinceFlush = 0;
    os_unfair_lock_unlock(&_lock);

    if (![arr writeToFile:TG_HISTORY_PATH atomically:YES]) {
        TGErr(@"温控记录写盘失败");
        return;
    }
    // thermalmonitord 是 root，写出来默认 root:wheel 0600，设置面板（mobile）读不到
    chown(TG_HISTORY_PATH.fileSystemRepresentation, 501, 501);
    chmod(TG_HISTORY_PATH.fileSystemRepresentation, 0644);
}

- (void)clear {
    os_unfair_lock_lock(&_lock);
    tg_hist_clear(&_ring);
    os_unfair_lock_unlock(&_lock);
    [[NSFileManager defaultManager] removeItemAtPath:TG_HISTORY_PATH error:NULL];
    TGInfo(@"温控记录已清空");
}

#pragma mark - 采样

- (void)recordBatteryC:(double)batC
                  dieC:(double)dieC
               targetW:(double)targetW
               actualW:(double)actualW
             appliedMA:(NSInteger)appliedMA
               allowed:(NSInteger)allowedMHz
              charging:(BOOL)charging
                 valve:(BOOL)valve
             guardMask:(uint32_t)guardMask
             tempValid:(BOOL)tempValid {
    TGConfig *c = TGConfig.shared;
    if (!c.historyEnabled) return;

    double now = [[NSDate date] timeIntervalSince1970];
    double interval = (double)c.historyInterval;

    os_unfair_lock_lock(&_lock);
    if (_lastSampleAt > 0 && (now - _lastSampleAt) < interval) {
        os_unfair_lock_unlock(&_lock);
        return;                            // 还没到采样点
    }
    _lastSampleAt = now;

    TGHistSample s = {0};
    s.t          = (int64_t)now;
    s.batC       = tempValid ? (float)batC : -1.0f;
    s.dieC       = tempValid ? (float)dieC : -1.0f;
    s.targetW    = (float)targetW;
    s.actualW    = (float)actualW;
    s.appliedMA  = (int32_t)appliedMA;
    s.allowedMHz = (int32_t)allowedMHz;
    s.charging   = charging ? 1 : 0;
    s.valve      = valve ? 1 : 0;
    s.tempValid  = tempValid ? 1 : 0;
    s.guardMask  = guardMask;

    tg_hist_push(&_ring, &s);
    int since = ++_sinceFlush;
    NSInteger cnt = tg_hist_count(&_ring);
    os_unfair_lock_unlock(&_lock);

    self.sampleCountCache = cnt;

    if (since >= TG_HISTORY_FLUSH_EVERY) [self flush];
}

- (NSInteger)sampleCount {
    os_unfair_lock_lock(&_lock);
    NSInteger n = tg_hist_count(&_ring);
    os_unfair_lock_unlock(&_lock);
    return n;
}

#pragma mark - 报告

- (NSString *)textReport {
    TGHistRing copy;
    os_unfair_lock_lock(&_lock);
    copy = _ring;
    os_unfair_lock_unlock(&_lock);

    int n = tg_hist_count(&copy);
    if (n == 0) return @"还没有记录。启用后每 30 秒采一个样本，最多保留 24 小时。";

    TGHistStats st;
    tg_hist_stats(&copy, &st);

    char span[32];
    tg_hist_span_text(tg_hist_span_seconds(&copy), span, sizeof(span));

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"样本 %d 条，跨度 %s\n\n", n, span];

    [out appendString:@"电池温度  "];
    char spark[64];
    tg_hist_sparkline(&copy, 0, 'b', " .:-=+*#%@", 0, 0, spark, sizeof(spark));
    [out appendFormat:@"%s\n", spark];
    [out appendFormat:@"  低 %.1f°C / 均 %.1f°C / 高 %.1f°C\n\n",
        st.minBatC, st.avgBatC, st.maxBatC];

    [out appendString:@"实际功率  "];
    tg_hist_sparkline(&copy, 0, 'a', " .:-=+*#%@", 0, 0, spark, sizeof(spark));
    [out appendFormat:@"%s\n", spark];
    [out appendFormat:@"  低 %.1fW / 均 %.1fW / 高 %.1fW\n\n",
        st.minActualW, st.avgActualW, st.maxActualW];

    [out appendFormat:@"充电样本：%d / %d\n", st.chargeSamples, n];
    [out appendFormat:@"被限流：%d 次采样\n", st.limitedSamples];
    if (st.valveSamples > 0) [out appendFormat:@"安全阀打开：%d 次\n", st.valveSamples];
    if (st.guardSamples > 0) [out appendFormat:@"保护开关跳闸：%d 次\n", st.guardSamples];

    return out;
}

- (NSString *)exportCSV {
    TGHistRing copy;
    os_unfair_lock_lock(&_lock);
    copy = _ring;
    os_unfair_lock_unlock(&_lock);

    int n = tg_hist_count(&copy);
    if (n == 0) return nil;

    NSMutableString *csv = [NSMutableString string];
    [csv appendFormat:@"%s\n", tg_hist_csv_header()];

    char row[256];
    for (int i = 0; i < n; i++) {
        TGHistSample s;
        if (!tg_hist_at(&copy, i, &s)) continue;
        if (tg_hist_csv_row(&s, row, sizeof(row)) > 0)
            [csv appendFormat:@"%s\n", row];
    }

    NSString *path = @"/var/mobile/Library/Preferences/com.noct.thermalguard.history.csv";
    NSError *err = nil;
    if (![csv writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        TGErr(@"CSV 导出失败: %@", err);
        return nil;
    }
    return path;
}

@end
