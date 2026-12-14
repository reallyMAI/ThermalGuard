//
//  TGConfig.m
//
#import "TGConfig.h"
#import "TGLog.h"
#import <sys/sysctl.h>
#import <stdlib.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>

static NSString *const kDefaultsPath =
    @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist";

@interface TGConfig ()
@property (atomic, readwrite) BOOL      antiThrottle;
@property (atomic, readwrite) BOOL      antiDim;
@property (atomic, readwrite) BOOL        historyEnabled;
@property (atomic, readwrite) NSInteger   historyInterval;
@property (atomic, readwrite) BOOL      safeValve;
@property (atomic, readwrite) double    safeValveC;
@property (atomic, readwrite) BOOL        guardEnabled;
@property (atomic, readwrite) double    guardSocC;
@property (atomic, readwrite) double    guardBatteryC;
@property (atomic, readwrite) BOOL        guardAutoRecover;
@property (atomic, readwrite) double    guardHysteresisC;
@property (atomic, readwrite) NSInteger   guardFailCount;
@property (atomic, readwrite) NSInteger   guardMissCount;
@property (atomic, readwrite) BOOL        guardClearRequest;
@property (atomic, readwrite) NSInteger hardwareMaxMHz;
@property (atomic, readwrite) NSString *modelName;
- (void)detectHardware;
@end

@implementation TGConfig

+ (instancetype)shared {
    static TGConfig *inst;
    static dispatch_once_t tok;
    dispatch_once(&tok, ^{ inst = [[TGConfig alloc] init]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _antiThrottle    = NO;
        _antiDim         = NO;
        _safeValve       = YES;
        _safeValveC      = 70.0;    // 与下面 load 时的默认值保持一致，68 是遗留死值
        _guardEnabled    = YES;
        _guardSocC       = 72.0;    // 比安全阀高 4°C：安全阀是瞬时兜底，保护开关是锁存
        _guardBatteryC   = 45.0;
        _guardAutoRecover = YES;
        _guardHysteresisC = 2.0;
        _guardFailCount  = 5;
        _guardMissCount  = 10;
        _historyEnabled    = YES;
        _historyInterval   = 30;
        [self detectHardware];
        [self reload];
    }
    return self;
}

#pragma mark - 机型 → 大核标称频率

- (void)detectHardware {
    char buf[128] = {0};
    size_t len = sizeof(buf);
    NSString *machine = @"unknown";
    if (sysctlbyname("hw.machine", buf, &len, NULL, 0) == 0 && buf[0])
        machine = [NSString stringWithUTF8String:buf];
    self.modelName = machine;

    static NSDictionary<NSString *, NSNumber *> *table;
    static dispatch_once_t tok;
    dispatch_once(&tok, ^{
        // 前缀 → 大核标称 MHz
        table = @{
            @"iPhone10,": @2390,   // A11  X / 8
            @"iPhone11,": @2490,   // A12  XS / XR
            @"iPhone12,": @2650,   // A13  11 系列
            @"iPhone13,": @3090,   // A14  12 系列
            @"iPhone14,": @3230,   // A15  13 系列
            @"iPhone15,": @3460,   // A16  14 系列
            @"iPhone16,": @3780,   // A17  15 系列
            @"iPhone17,": @4220,   // A18  16 系列
            @"iPhone18,": @4400,   // A19  17 系列
        };
    });

    NSInteger mhz = 0;
    for (NSString *key in table) {
        if ([machine hasPrefix:key]) {
            mhz = [table[key] integerValue];
            break;
        }
    }
    if (mhz == 0) {
        mhz = 3000;
        TGInfo(@"未知机型 %@ → 保守默认 %ldMHz", machine, (long)mhz);
    }
    self.hardwareMaxMHz = mhz;
    TGLog(@"hardware=%@ maxMHz=%ld", machine, (long)mhz);
}

#pragma mark - 读偏好（走 CF，避开本插件自己 hook 的 NSDictionary selector）

static BOOL tg_num(CFTypeRef v, double *out) {
    if (!v) return NO;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        double d = 0;
        if (!CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d)) return NO;
        *out = d;
        return YES;
    }
    if (CFGetTypeID(v) == CFStringGetTypeID()) {   // PSEditTextCell 存字符串
        CFStringRef s = (CFStringRef)v;
        char buf[64] = {0};
        const char *c = CFStringGetCStringPtr(s, kCFStringEncodingUTF8);
        if (!c) {
            if (!CFStringGetCString(s, buf, sizeof(buf), kCFStringEncodingUTF8)) return NO;
            c = buf;
        }
        char *end = NULL;
        double d = strtod(c, &end);
        if (end == c) return NO;
        *out = d;
        return YES;
    }
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
        return YES;
    }
    return NO;
}

static BOOL tg_bool(CFDictionaryRef d, CFStringRef k, BOOL def) {
    double v = def;
    if (tg_num(d ? CFDictionaryGetValue(d, k) : NULL, &v)) return v != 0;
    return def;
}

static double tg_dbl(CFDictionaryRef d, CFStringRef k, double def) {
    double v = def;
    if (tg_num(d ? CFDictionaryGetValue(d, k) : NULL, &v)) return v;
    return def;
}

// 读用户（mobile）域的全部偏好。
//
// 关键：thermalmonitord 是沙盒进程，沙盒既禁止读 /var/mobile/Library/Preferences
// （实测 dictionaryWithContentsOfFile 和 CFReadStream 都失败），也读不到
// CurrentUser（=root）域的 AppValue（返回 nil）。所以面板里改的任何开关
// 都传不进来 —— 插件一直以代码默认值运行（antiThrottle 默认 NO）。
//
// 唯一可行通路：CFPreferencesCopyMultiple 指定 userName = "mobile"，
// 由 cfprefsd（非沙盒）代为读取。实测可拿到全部键。
static CFDictionaryRef tg_copy_mobile_prefs(void) {
    CFStringRef dom = CFSTR("com.noct.thermalguard");
    // 注意：CFPreferencesCopyMultiple 在指定 userName 时实测返回 NULL，
    // 必须用 CopyKeyList + 逐键 CopyValue（后者实测可用）。
    CFArrayRef keys = CFPreferencesCopyKeyList(dom, CFSTR("mobile"),
                                               kCFPreferencesCurrentHost);
    if (!keys) return NULL;

    CFMutableDictionaryRef out = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFIndex n = CFArrayGetCount(keys);
    for (CFIndex i = 0; i < n; i++) {
        CFStringRef k = (CFStringRef)CFArrayGetValueAtIndex(keys, i);
        if (!k || CFGetTypeID(k) != CFStringGetTypeID()) continue;
        CFPropertyListRef v = CFPreferencesCopyValue(k, dom, CFSTR("mobile"),
                                                     kCFPreferencesCurrentHost);
        if (v) {
            CFDictionarySetValue(out, k, v);
            CFRelease(v);
        }
    }
    CFRelease(keys);
    return out;
}

static NSDictionary *tg_read_plist(NSString *path) {
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault,
                       (__bridge CFStringRef)path, kCFURLPOSIXPathStyle, false);
    if (!url) return nil;
    CFReadStreamRef st = CFReadStreamCreateWithFile(kCFAllocatorDefault, url);
    CFDictionaryRef dict = NULL;
    if (st && CFReadStreamOpen(st)) {
        dict = CFPropertyListCreateWithStream(kCFAllocatorDefault, st, 0,
                                              kCFPropertyListImmutable, NULL, NULL);
        CFReadStreamClose(st);
    }
    if (st) CFRelease(st);
    CFRelease(url);
    if (!dict) return nil;
    NSDictionary *out = (__bridge_transfer NSDictionary *)dict;
    return [out isKindOfClass:[NSDictionary class]] ? out : nil;
}

- (void)reload {
    // 优先走 cfprefsd 读 mobile 域（沙盒内唯一可行通路）；读不到才退回文件
    CFDictionaryRef mobile = tg_copy_mobile_prefs();
    NSDictionary *raw = mobile ? (__bridge_transfer NSDictionary *)mobile
                               : tg_read_plist(kDefaultsPath);
    CFDictionaryRef d = (__bridge CFDictionaryRef)raw;

    self.antiThrottle = tg_bool(d, CFSTR("antiThrottle"), NO);
    self.antiDim      = tg_bool(d, CFSTR("antiDim"), NO);
    self.safeValve    = tg_bool(d, CFSTR("keepSafeValve"), YES);
    self.safeValveC   = tg_dbl(d, CFSTR("safeValveCelsius"), 70.0);   // 安全阀默认阈值（原始传感器单位）

    // 保护开关
    self.guardEnabled     = tg_bool(d, CFSTR("keepGuard"), YES);
    self.guardSocC        = tg_dbl(d, CFSTR("guardSocCelsius"), 72.0);
    self.guardBatteryC    = tg_dbl(d, CFSTR("guardBatteryCelsius"), 45.0);
    self.guardAutoRecover = tg_bool(d, CFSTR("guardAutoRecover"), YES);
    self.guardHysteresisC = tg_dbl(d, CFSTR("guardHysteresisCelsius"), 2.0);
    self.guardFailCount   = (NSInteger)tg_dbl(d, CFSTR("guardFailCount"), 5);
    self.guardMissCount   = (NSInteger)tg_dbl(d, CFSTR("guardMissCount"), 10);
    self.guardClearRequest = tg_bool(d, CFSTR("guardClearRequest"), NO);

    if (self.guardSocC < 45.0)  self.guardSocC = 45.0;
    if (self.guardSocC > 105.0) self.guardSocC = 105.0;
    if (self.guardBatteryC < 38.0) self.guardBatteryC = 38.0;
    if (self.guardBatteryC > 60.0) self.guardBatteryC = 60.0;
    if (self.guardHysteresisC < 0.5) self.guardHysteresisC = 0.5;
    if (self.guardHysteresisC > 8.0) self.guardHysteresisC = 8.0;
    if (self.guardFailCount < 1) self.guardFailCount = 1;
    if (self.guardFailCount > 50) self.guardFailCount = 50;
    if (self.guardMissCount < 1) self.guardMissCount = 1;
    if (self.guardMissCount > 50) self.guardMissCount = 50;

    // 保护开关的温度上限必须低于安全阀，否则安全阀永远先触发、锁存层形同虚设
    if (self.guardSocC <= self.safeValveC + 1.0) {
        double orig = self.guardSocC;
        self.guardSocC = self.safeValveC + 3.0;
        TGInfo(@"保护开关 SoC 上限 %.0f°C 过高，已抬到 %.0f°C（须高于安全阀 %.0f°C）",
               orig, self.guardSocC, self.safeValveC);
    }

    // 温控记录
    self.historyEnabled  = tg_bool(d, CFSTR("historyEnabled"), YES);
    self.historyInterval = (NSInteger)tg_dbl(d, CFSTR("historyInterval"), 30);
    if (self.historyInterval < 5)   self.historyInterval = 5;
    if (self.historyInterval > 300) self.historyInterval = 300;

    TGInfo(@"reload: throttle=%d dim=%d history=%d@%lds",
           self.antiThrottle, self.antiDim,
           self.historyEnabled, (long)self.historyInterval);
    TGInfo(@"保护：valve=%d@%.0f°C guard=%d soc=%.0f°C bat=%.0f°C auto=%d 回差=%.1f fail=%ld miss=%ld",
           self.safeValve, self.safeValveC, self.guardEnabled,
           self.guardSocC, self.guardBatteryC, self.guardAutoRecover,
           self.guardHysteresisC, (long)self.guardFailCount, (long)self.guardMissCount);
}

#pragma mark - 便利方法

// 消费一次性恢复请求。必须自己写回 false，否则 dylib 每次 reload 都会重复清除跳闸，
// 保护开关就等于永不生效。
- (void)clearGuardRequestFlag {
    if (!self.guardClearRequest) return;

    // 沙盒内写不了 /var/mobile，改由 cfprefsd 代写到 mobile 域
    CFPreferencesSetValue(CFSTR("guardClearRequest"), kCFBooleanFalse,
                          CFSTR("com.noct.thermalguard"), CFSTR("mobile"),
                          kCFPreferencesCurrentHost);
    CFPreferencesSynchronize(CFSTR("com.noct.thermalguard"), CFSTR("mobile"),
                            kCFPreferencesCurrentHost);

    self.guardClearRequest = NO;
    TGInfo(@"手动恢复请求已消费");
}

// 两个功能开关各自独立生效，不再被「总开关」或「模式」串联。
// 现在的语义：
//   antiThrottle → 只管降频
//   antiDim      → 只管降亮度
- (BOOL)throttleActive {
    return self.antiThrottle;
}

- (BOOL)dimActive {
    return self.antiDim;
}

- (BOOL)anyFeatureActive {
    return self.antiThrottle || self.antiDim;
}

@end
