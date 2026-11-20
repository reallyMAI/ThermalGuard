//
//  TGCharger.m
//
#import "TGCharger.h"
#import "TGSensor.h"
#import "TGConfig.h"
#import "TGLog.h"

#import <IOKit/IOKitLib.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <math.h>
#import <string.h>

#ifndef kIOMainPortDefault
// iOS 15+ 才有 kIOMainPortDefault；我们的最低目标是 15.0，所以直接用它。
// 注意不要退回 kIOMasterPortDefault —— 那个在 iOS 上被标成 __API_UNAVAILABLE。
#define kIOMainPortDefault MACH_PORT_NULL
#endif

// iOS 上的 IOKit 属性写入：
//   IORegistryEntrySetCFProperty / ...SetCFProperties 两个版本在 SDK 头文件里
//   都标了 __API_UNAVAILABLE(ios)，直接调用过不了编译。
//   但它们确实存在于 IOKit.tbd 的导出表里（无根/roothide 下运行时可用），
//   所以走 dlsym 在运行期取符号：拿得到就用，拿不到就返回 NO，
//   执行梯子自然降级到 L4。这样也比硬编码调用更诚实 —— 符号不存在时
//   我们立刻知道，而不是链出一个启动即崩的二进制。
typedef kern_return_t (*tg_setprops_fn)(io_registry_entry_t, CFTypeRef);

static tg_setprops_fn tg_setprops(void) {
    static tg_setprops_fn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (tg_setprops_fn)dlsym(RTLD_DEFAULT, "IORegistryEntrySetCFProperties");
        if (!fn) TGInfo(@"IORegistryEntrySetCFProperties 不可用 → 充电限流只能走 L4");
    });
    return fn;
}

// 一次设一个键：把「属性名 → 值」包成单键字典传给复数版接口，语义等价
static BOOL tg_registry_set_property(io_registry_entry_t entry,
                                     CFStringRef key, CFTypeRef value) {
    if (!entry || !key || !value) return NO;
    tg_setprops_fn fn = tg_setprops();
    if (!fn) return NO;

    CFStringRef keys[1]   = { key };
    CFTypeRef   values[1] = { value };
    CFDictionaryRef dict = CFDictionaryCreate(kCFAllocatorDefault,
                                              (const void **)keys,
                                              (const void **)values, 1,
                                              &kCFTypeDictionaryKeyCallBacks,
                                              &kCFTypeDictionaryValueCallBacks);
    if (!dict) return NO;
    kern_return_t kr = fn(entry, dict);
    CFRelease(dict);
    return kr == KERN_SUCCESS;
}

// 拿不到协商电压时的兜底值（V）。用 9V 而不是 5V：
// PD 快充最常见就是 9V 档，按 9V 算出的电流更小、限制更狠；
// 按 5V 算会放大 1.8 倍，直接限不住。
static const double kTGDefaultUSBVoltage = 9.0;

// 曲线模式的地板：低于此值会边充边掉电
static const double kTGCurveFloorW = 15.0;
// 手动档位的地板：用户明确要求涓流/暂停，必须放行到充电 IC 的最低档。
// 500mA × 5V = 2.5W，与 currentForWatts 的下限对齐。
static const double kTGManualFloorW = 2.5;

@interface TGCharger ()
@property (atomic, readwrite) TGActuatorLevel level;
@property (atomic, readwrite) NSInteger appliedCurrentMA;
@property (atomic, readwrite) double    appliedWatts;
@property (atomic, readwrite) NSInteger savedInputLimit;      // 原始值，用于回滚
@property (atomic, readwrite) BOOL      savedLimitValid;
@end

@implementation TGCharger {
    io_service_t _svc;
    os_unfair_lock _lock;
}

+ (instancetype)shared {
    static TGCharger *inst;
    static dispatch_once_t tok;
    dispatch_once(&tok, ^{ inst = [[TGCharger alloc] init]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        // OS_UNFAIR_LOCK_INIT 就是 {0}，ivar 直接 memset 清零即可
        memset(&_lock, 0, sizeof(_lock));
        _level = TGActuatorNone;
        _appliedCurrentMA = 0;
        _appliedWatts = 0;
        _savedInputLimit = 0;
        _savedLimitValid = NO;
    }
    return self;
}

#pragma mark - 服务与属性读写

- (io_service_t)service {
    if (!_svc) {
        _svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                           IOServiceMatching("AppleSmartBattery"));
        if (!_svc) TGErr(@"AppleSmartBattery 未找到");
    }
    return _svc;
}

- (CFTypeRef)copyProp:(CFStringRef)key {
    io_service_t svc = [self service];
    if (!svc) return NULL;
    return IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
}

- (BOOL)writeProp:(CFStringRef)key value:(CFTypeRef)value {
    io_service_t svc = [self service];
    if (!svc || !value) return NO;
    BOOL ok = tg_registry_set_property(svc, key, value);
    if (!ok) TGLog(@"write %@ failed", key);
    return ok;
}

- (BOOL)writeInt:(int64_t)v forKey:(CFStringRef)key {
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &v);
    if (!n) return NO;
    BOOL ok = [self writeProp:key value:n];
    CFRelease(n);
    return ok;
}

- (BOOL)writeDict:(NSDictionary *)d forKey:(CFStringRef)key {
    return [self writeProp:key value:(__bridge CFTypeRef)d];
}

// 逐级回读确认：写完立刻把属性读回来，值不对就当失败（很多机型会静默忽略写入）
- (BOOL)verifyInt:(int64_t)expect forKey:(CFStringRef)key tolerance:(int64_t)tol {
    CFTypeRef p = [self copyProp:key];
    if (!p) return NO;
    int64_t got = INT64_MIN;
    if (CFGetTypeID(p) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)p, kCFNumberSInt64Type, &got);
    CFRelease(p);
    if (got == INT64_MIN) return NO;
    int64_t diff = got > expect ? got - expect : expect - got;
    return diff <= tol;
}

#pragma mark - 探测

- (TGActuatorLevel)probe {
    if (![self service]) return TGActuatorThermal;

    // L1: InputCurrentLimit 可读可写？
    CFTypeRef p = [self copyProp:CFSTR("InputCurrentLimit")];
    BOOL readable = (p && CFGetTypeID(p) == CFNumberGetTypeID());
    if (p) CFRelease(p);

    if (readable) {
        // 先读原值存着，再写一次同样的值验证可写性（不改行为）
        int64_t orig = 0;
        CFTypeRef p2 = [self copyProp:CFSTR("InputCurrentLimit")];
        if (p2) {
            CFNumberGetValue((CFNumberRef)p2, kCFNumberSInt64Type, &orig);
            CFRelease(p2);
        }
        if (orig > 0) {
            [self rememberOriginalLimit:orig];
            if ([self writeInt:orig forKey:CFSTR("InputCurrentLimit")] &&
                [self verifyInt:orig forKey:CFSTR("InputCurrentLimit") tolerance:1]) {
                self.level = TGActuatorBattery;
                TGInfo(@"执行层 L1（InputCurrentLimit）可用，原值 %lld mA", orig);
                return self.level;
            }
        }
    }

    // L2: ChargerData 字典可写？
    CFTypeRef cd = [self copyProp:CFSTR("ChargerData")];
    BOOL hasCharger = (cd && CFGetTypeID(cd) == CFDictionaryGetTypeID());
    if (cd) CFRelease(cd);
    if (hasCharger) {
        NSDictionary *orig = (__bridge_transfer NSDictionary *)[self copyProp:CFSTR("ChargerData")];
        if (orig && [self writeDict:orig forKey:CFSTR("ChargerData")]) {
            self.level = TGActuatorCharger;
            TGInfo(@"执行层 L2（ChargerData）可用");
            return self.level;
        }
    }

    // L3: AdapterDetails 可写？（写了会触发重新协商，有掉电重连风险，放最后）
    CFTypeRef ad = [self copyProp:CFSTR("AdapterDetails")];
    BOOL hasAdapter = (ad && CFGetTypeID(ad) == CFDictionaryGetTypeID());
    if (ad) CFRelease(ad);
    if (hasAdapter) {
        NSDictionary *orig = (__bridge_transfer NSDictionary *)[self copyProp:CFSTR("AdapterDetails")];
        if (orig && [self writeDict:orig forKey:CFSTR("AdapterDetails")]) {
            self.level = TGActuatorAdapter;
            TGInfo(@"执行层 L3（AdapterDetails）可用");
            return self.level;
        }
    }

    self.level = TGActuatorThermal;
    TGInfo(@"仅 L4（降 CPU 功耗）可用：这台机器的充电 IC 属性不接受用户态写入");
    return self.level;
}

- (void)rememberOriginalLimit:(int64_t)ma {
    os_unfair_lock_lock(&_lock);
    if (!_savedLimitValid) {
        _savedInputLimit = (NSInteger)ma;
        _savedLimitValid = YES;
    }
    os_unfair_lock_unlock(&_lock);
}
#pragma mark - 施加限制

- (int64_t)currentForWatts:(double)watts {
    // 目标瓦数 → 输入侧电流上限。
    // 必须用充电器当前协商电压换算：9V 档下按 5V 算会把电流上限放大 1.8 倍，
    // 等于没限住（27W 照充）。拿不到电压就按 9V 估——这是 PD 快充最常见的档位，
    // 比 5V 保守，宁可限得狠一点也不要限不住。
    double volts = TGSensorAdapterVolts();
    if (volts == TG_WATT_UNKNOWN || volts < 3.0) volts = kTGDefaultUSBVoltage;

    double amps = watts / volts;
    int64_t ma = (int64_t)llround(amps * 1000.0);
    if (ma < 500)  ma = 500;      // 500mA 以下充电 IC 通常不接受
    if (ma > 5000) ma = 5000;     // 5A 上限，超过没有意义
    return ma;
}

- (TGChargerResult)applyWatts:(double)watts {
    return [self applyWatts:watts allowBelowFloor:NO];
}

// allowBelowFloor=YES 给手动档位（涓流/暂停）用，可以突破 15W 地板。
// 曲线模式永远传 NO —— 15W 下限是防「边充边掉电」的硬约束。
- (TGChargerResult)applyWatts:(double)watts allowBelowFloor:(BOOL)allowBelowFloor {
    if (watts <= 0) { [self restore]; return TGChargerOK; }
    if (![self service]) return TGChargerNoService;

    // 不允许超过充电器当前协商瓦数：那是"越限"，不是"限流"
    double negotiated = TGSensorNegotiatedWatts();
    if (negotiated > 0 && watts > negotiated) watts = negotiated;

    // 地板。曲线模式 15W（防边充边掉电），手动档位 2.5W。
    double floorW = allowBelowFloor ? kTGManualFloorW : kTGCurveFloorW;
    if (watts < floorW) watts = floorW;

    int64_t targetMA = [self currentForWatts:watts];

    if (self.level == TGActuatorNone) [self probe];

    // 目标没变就跳过写入 —— 但先回读确认系统没有把我们的限制重置掉。
    // 充电 IC 会周期性重算 InputCurrentLimit，如果我们只按"上次写过"就跳过，
    // 限流会静默丢失（表现为充一会儿又满速）。所以漂移了就重写。
    if (self.appliedCurrentMA == targetMA && self.appliedWatts > 0) {
        if (self.level != TGActuatorBattery) return TGChargerNoop;
        int64_t cur = 0;
        CFTypeRef p = [self copyProp:CFSTR("InputCurrentLimit")];
        if (p) {
            if (CFGetTypeID(p) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)p, kCFNumberSInt64Type, &cur);
            CFRelease(p);
        }
        int64_t diff = cur > targetMA ? cur - targetMA : targetMA - cur;
        if (cur > 0 && diff <= 100) return TGChargerNoop;   // 没漂，省一次写
        TGLog(@"限流被系统重置（现 %lld / 目标 %lld）→ 重写", cur, targetMA);
    }

    switch (self.level) {
        case TGActuatorBattery: {
            if ([self writeInt:targetMA forKey:CFSTR("InputCurrentLimit")] &&
                [self verifyInt:targetMA forKey:CFSTR("InputCurrentLimit") tolerance:50]) {
                self.appliedCurrentMA = (NSInteger)targetMA;
                self.appliedWatts = watts;
                TGLog(@"L1 限流 → %lld mA (目标 %.1fW)", targetMA, watts);
                return TGChargerOK;
            }
            TGErr(@"L1 写入未生效，尝试回滚原值");
            if (self.savedLimitValid)
                [self writeInt:self.savedInputLimit forKey:CFSTR("InputCurrentLimit")];
            self.appliedCurrentMA = 0;
            self.appliedWatts = 0;
            return TGChargerWriteFail;
        }

        case TGActuatorCharger: {
            NSDictionary *orig = (__bridge_transfer NSDictionary *)[self copyProp:CFSTR("ChargerData")];
            if (!orig) return TGChargerWriteFail;
            NSMutableDictionary *m = [orig mutableCopy];
            m[@"ChargingCurrent"]     = @(targetMA);
            m[@"InputCurrentLimit"]   = @(targetMA);
            if ([self writeDict:m forKey:CFSTR("ChargerData")]) {
                self.appliedCurrentMA = (NSInteger)targetMA;
                self.appliedWatts = watts;
                return TGChargerOK;
            }
            [self writeDict:orig forKey:CFSTR("ChargerData")];   // 回滚
            return TGChargerWriteFail;
        }

        case TGActuatorAdapter: {
            NSDictionary *orig = (__bridge_transfer NSDictionary *)[self copyProp:CFSTR("AdapterDetails")];
            if (!orig) return TGChargerWriteFail;
            NSMutableDictionary *m = [orig mutableCopy];
            double volts = 5.0;
            id v = orig[@"Voltage"];
            if ([v isKindOfClass:[NSNumber class]] && [v doubleValue] > 0)
                volts = [v doubleValue] / 1000.0;
            double ma = watts / (volts > 0 ? volts : 5.0) * 1000.0;
            m[@"Current"] = @((NSInteger)llround(ma));
            m[@"Watts"]   = @((NSInteger)llround(watts));
            if ([self writeDict:m forKey:CFSTR("AdapterDetails")]) {
                self.appliedCurrentMA = (NSInteger)llround(ma);
                self.appliedWatts = watts;
                return TGChargerOK;
            }
            [self writeDict:orig forKey:CFSTR("AdapterDetails")];
            return TGChargerWriteFail;
        }

        case TGActuatorThermal:
        default: {
            // 只剩「降整机功耗」这一手：调用方（Tweak.x）已经按曲线压了 CPU 上限，
            // 这里只记录目标值，不做 IOKit 写入。
            self.appliedCurrentMA = 0;
            self.appliedWatts = watts;
            return TGChargerOK;
        }
    }
}

- (void)restore {
    if (self.savedLimitValid) {
        [self writeInt:self.savedInputLimit forKey:CFSTR("InputCurrentLimit")];
    }
    self.appliedCurrentMA = 0;
    self.appliedWatts = 0;
    TGLog(@"限制已撤销（回滚到 %ld mA）", (long)self.savedInputLimit);
}

#pragma mark - 回读

- (double)currentWatts {
    return TGSensorInputWatts();
}

- (double)negotiatedWatts {
    return TGSensorNegotiatedWatts();
}

- (NSInteger)notChargingReason {
    NSDictionary *cd = (__bridge_transfer NSDictionary *)[self copyProp:CFSTR("ChargerData")];
    id v = cd[@"NotChargingReason"];
    return [v isKindOfClass:[NSNumber class]] ? [v integerValue] : -1;
}

- (NSInteger)usbBusAllocation {
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault,
                                                 IOServiceMatching("AppleUSBHostPort"));
    if (!s) return -1;
    CFTypeRef v = IORegistryEntryCreateCFProperty(s, CFSTR("kUSBBusCurrentAllocation"),
                                                  kCFAllocatorDefault, 0);
    IOObjectRelease(s);
    if (!v) return -1;
    NSInteger n = -1;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int64_t x = 0;
        CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &x);
        n = (NSInteger)x;
    }
    CFRelease(v);
    return n;
}

- (NSDictionary *)diagnostics {
    static NSString *const names[] = {
        @"未探测", @"L1 InputCurrentLimit", @"L2 ChargerData",
        @"L3 AdapterDetails", @"L4 CPU 降功耗（仅软件）"
    };
    NSInteger lv = self.level;
    if (lv < 0 || lv > 4) lv = 0;
    return @{
        @"actuatorLevel": @(lv),
        @"actuatorName":  names[lv],
        @"appliedMA":     @(self.appliedCurrentMA),
        @"appliedW":      @(self.appliedWatts),
        @"savedMA":       @(self.savedInputLimit),
        @"negotiatedW":   @([self negotiatedWatts]),
        @"actualW":       @([self currentWatts]),
    };
}

@end
