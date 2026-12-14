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
    // 从偏好域读回上次落盘的样本（进程重启后接着用，不再清零）
    CFArrayRef arr = CFPreferencesCopyValue(TG_HISTORY_KEY, TG_HISTORY_DOMAIN,
                                            TG_HISTORY_USER, kCFPreferencesCurrentHost);
    if (!arr) return;
    if (CFGetTypeID(arr) != CFArrayGetTypeID()) { CFRelease(arr); return; }
    NSArray *list = (__bridge_transfer NSArray *)arr;
    if (list.count == 0) return;

    os_unfair_lock_lock(&_lock);
    tg_hist_init(&_ring);
    for (id item in list) {
        if (![item isKindOfClass:[NSString class]]) continue;
        TGHistSample s = {0};
        if (!tg_hist_parse_line([(NSString *)item UTF8String], &s)) continue;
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
        char row[128];
        if (tg_hist_line(&s, row, sizeof(row)) > 0)
            [arr addObject:[NSString stringWithUTF8String:row]];
    }
    _sinceFlush = 0;
    os_unfair_lock_unlock(&_lock);

    if (arr.count == 0) return;

    // 走 cfprefsd：这是沙盒进程唯一能真正落盘的通道
    CFPreferencesSetValue(TG_HISTORY_KEY, (__bridge CFPropertyListRef)arr,
                          TG_HISTORY_DOMAIN, TG_HISTORY_USER, kCFPreferencesCurrentHost);
    if (!CFPreferencesSynchronize(TG_HISTORY_DOMAIN, TG_HISTORY_USER,
                                  kCFPreferencesCurrentHost))
        TGErr(@"温控记录写入偏好域失败");
}

- (void)clear {
    os_unfair_lock_lock(&_lock);
    tg_hist_clear(&_ring);
    os_unfair_lock_unlock(&_lock);
    CFPreferencesSetValue(TG_HISTORY_KEY, NULL, TG_HISTORY_DOMAIN,
                          TG_HISTORY_USER, kCFPreferencesCurrentHost);
    CFPreferencesSynchronize(TG_HISTORY_DOMAIN, TG_HISTORY_USER, kCFPreferencesCurrentHost);
    TGInfo(@"温控记录已清空");
}

#pragma mark - 采样

- (void)recordBatteryC:(double)batC
                  dieC:(double)dieC
                  nits:(double)nits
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
    s.nits       = (nits > 0) ? (float)nits : -1.0f;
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

    // %s 按 MacRoman 解释，走势图是 UTF-8 方块字符 —— 必须显式转 NSString
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"样本 %d 条，跨度 %@\n\n", n,
        [NSString stringWithUTF8String:span] ?: @""];

    [out appendString:@"电池温度  "];
    char spark[TG_SPARK_BUF];
    tg_hist_sparkline(&copy, 0, 'b', TG_SPARK_GRADIENT, 0, 0, spark, sizeof(spark));
    [out appendFormat:@"%@\n", [NSString stringWithUTF8String:spark] ?: @""];
    [out appendFormat:@"  低 %.1f°C / 均 %.1f°C / 高 %.1f°C\n\n",
        st.minBatC, st.avgBatC, st.maxBatC];

    if (st.nitsCount > 0) {
        [out appendString:@"屏幕亮度  "];
        tg_hist_sparkline(&copy, 0, 'n', TG_SPARK_GRADIENT, 0, 0, spark, sizeof(spark));
        [out appendFormat:@"%@\n", [NSString stringWithUTF8String:spark] ?: @""];
        [out appendFormat:@"  低 %.0f / 均 %.0f / 高 %.0f nits\n\n",
            st.minNits, st.avgNits, st.maxNits];
    }

    [out appendFormat:@"充电样本：%d / %d\n", st.chargeSamples, n];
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
