//
//  TGSensor.m
//
#import "TGSensor.h"
#import "TGConfig.h"
#import "TGHooks.h"
#import "TGLog.h"

#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <ctype.h>
#include <math.h>
#import <os/lock.h>
#import <sys/time.h>

#ifndef kIOMainPortDefault
// iOS 15+ 才有；最低目标就是 15.0。kIOMasterPortDefault 在 iOS 上不可用。
#define kIOMainPortDefault MACH_PORT_NULL
#endif

static TGCommonProduct *g_product = nil;
static double  g_lastDie     = TG_TEMP_UNKNOWN;
static double  g_lastBattery = TG_TEMP_UNKNOWN;
static int64_t g_lastStampMs = 0;
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;

static io_service_t g_batterySvc = 0;

void TGSensorAttachCommonProduct(TGCommonProduct *obj) {
    os_unfair_lock_lock(&g_lock);
    g_product = obj;
    os_unfair_lock_unlock(&g_lock);
}

static int64_t tg_now_ms(void) {
    struct timeval tv; gettimeofday(&tv, NULL);
    return (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
}

static void tg_record(double die, double battery) {
    os_unfair_lock_lock(&g_lock);
    if (die != TG_TEMP_UNKNOWN) g_lastDie = die;
    if (battery != TG_TEMP_UNKNOWN) g_lastBattery = battery;
    g_lastStampMs = tg_now_ms();
    os_unfair_lock_unlock(&g_lock);
}

#pragma mark - battery 服务句柄

static io_service_t tg_battery_service(void) {
    if (!g_batterySvc) {
        g_batterySvc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                   IOServiceMatching("AppleSmartBattery"));
    }
    return g_batterySvc;
}

static CFTypeRef tg_battery_prop(CFStringRef key) {
    io_service_t svc = tg_battery_service();
    if (!svc) return NULL;
    return IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
}

static BOOL tg_battery_bool(CFStringRef key, BOOL def) {
    CFTypeRef p = tg_battery_prop(key);
    if (!p) return def;
    BOOL v = def;
    if (CFGetTypeID(p) == CFBooleanGetTypeID()) {
        v = CFBooleanGetValue((CFBooleanRef)p) ? YES : NO;
    } else if (CFGetTypeID(p) == CFNumberGetTypeID()) {
        int i = 0;
        if (CFNumberGetValue((CFNumberRef)p, kCFNumberIntType, &i)) v = (i != 0);
    }
    CFRelease(p);
    return v;
}

#pragma mark - 温度

// IOHID 直读核心温度。
// 真机实测：thermalmonitord 里 CommonProduct 的 arcVirtualTemperature /
// gasGaugeBatteryTemperature 一律返回 3000（= 30.00°C 假值），
// dieTempMaxMax 返回 -32768（无效标记）。所以不能依赖这些方法。
// IOHID 传感器（T01b~T05b 核心、gas gauge 电池）在 thermalmonitord 内可读，
// 实测与硬件真值一致（48.6°C / 38.8°C）。
static double tg_iohid_core_temp(void) {
    typedef void *(*create_fn)(CFAllocatorRef);
    typedef CFArrayRef (*copy_services_fn)(void *);
    typedef CFTypeRef (*copy_prop_fn)(void *, CFStringRef);
    typedef CFTypeRef (*copy_event_fn)(void *, int64_t, int32_t, int32_t);
    typedef double (*get_float_fn)(CFTypeRef, int32_t);

    static create_fn create = NULL;
    static copy_services_fn copyServices = NULL;
    static copy_prop_fn copyProperty = NULL;
    static copy_event_fn copyEvent = NULL;
    static get_float_fn getFloat = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 用 dlopen 而不是链接期依赖：HID.framework 若在 dyld 阶段解析失败，
        // 整个 dylib 加载就会中止，thermalmonitord 直接起不来（会形成崩溃循环，
        // 而且那时 %ctor 还没跑，自带的崩溃保护也救不了）。运行时打开才安全。
        void *h = dlopen("/System/Library/PrivateFrameworks/HID.framework/HID", RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/Frameworks/IOHID.framework/IOHID", RTLD_LAZY);
        if (!h) { TGErr(@"HID.framework 打开失败，温度回退到 CommonProduct"); return; }
        create       = (create_fn)dlsym(h, "IOHIDEventSystemClientCreate");
        copyServices = (copy_services_fn)dlsym(h, "IOHIDEventSystemClientCopyServices");
        copyProperty = (copy_prop_fn)dlsym(h, "IOHIDServiceClientCopyProperty");
        copyEvent    = (copy_event_fn)dlsym(h, "IOHIDServiceClientCopyEvent");
        getFloat     = (get_float_fn)dlsym(h, "IOHIDEventGetFloatValue");
    });
    if (!create || !copyServices || !copyEvent || !getFloat) return TG_TEMP_UNKNOWN;

    void *client = create(kCFAllocatorDefault);
    if (!client) return TG_TEMP_UNKNOWN;

    double best = TG_TEMP_UNKNOWN;
    CFArrayRef services = copyServices(client);
    if (services) {
        CFIndex n = CFArrayGetCount(services);
        for (CFIndex i = 0; i < n; i++) {
            void *svc = (void *)CFArrayGetValueAtIndex(services, i);
            if (!svc) continue;
            CFStringRef prod = copyProperty
                ? (CFStringRef)copyProperty(svc, CFSTR("Product")) : NULL;
            char name[128] = {0};
            BOOL isCore = NO;
            if (prod && CFGetTypeID(prod) == CFStringGetTypeID()) {
                CFStringGetCString(prod, name, sizeof(name), kCFStringEncodingUTF8);
                // 精确匹配 "T0xb"（CPU 核心温度）；T00Z 是恒定参考值不能用
                const char *t = strstr(name, "T0");
                if (t && strlen(t) >= 4 && t[3] == 'b' &&
                    isdigit((unsigned char)t[2])) isCore = YES;
            }
            if (prod) CFRelease(prod);
            if (!isCore) continue;

            CFTypeRef ev = copyEvent(svc, 15 /* kIOHIDEventTypeTemperature */, 0, 0);
            if (!ev) continue;
            double v = getFloat(ev, 15 << 16);
            CFRelease(ev);
            if (v > 0 && v < 150 && (best == TG_TEMP_UNKNOWN || v > best)) best = v;
        }
        CFRelease(services);
    }
    CFRelease(client);
    return best;
}

// CommonProduct 的定点值：0.01°C
static double TGNowSeconds(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static double tg_fixed_temp(int raw) {
    if (raw <= 0 || raw > 15000) return TG_TEMP_UNKNOWN;
    return raw / 100.0;
}

static int tg_send_int(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return 0;
    @try {
        return ((int (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (NSException *e) {
        TGLog(@"temp getter threw: %@", e);
        return 0;
    }
}

double TGSensorDieTemperature(void) {
    os_unfair_lock_lock(&g_lock);
    TGCommonProduct *cp = g_product;
    os_unfair_lock_unlock(&g_lock);

    // IOHID 优先：CommonProduct 的方法在 iOS 16.5 上返回假值 30.00°C
    // IOHID 每次要枚举 62 个传感器服务，很贵；而本模块会被 hook 高频调用
    // （setMaxCPUPowerTarget 每帧都可能进）。缓存 1 秒，滚动刷新。
    static double cache = TG_TEMP_UNKNOWN;
    static double cacheAt = 0;
    double now = TGNowSeconds();
    if (cache == TG_TEMP_UNKNOWN || (now - cacheAt) >= 1.0) {
        cache = tg_iohid_core_temp();
        cacheAt = now;
    }
    double c = cache;

    // CommonProduct 兜底，但排除 30.00°C 这个已知假值
    if (c == TG_TEMP_UNKNOWN && cp) {
        double raw = tg_fixed_temp(tg_send_int(cp, @selector(arcVirtualTemperature)));
        if (raw != TG_TEMP_UNKNOWN && fabs(raw - 30.0) > 0.5) c = raw;
    }

    if (c == TG_TEMP_UNKNOWN) {          // IOKit 兜底
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                       IOServiceMatching("AppleARMPlatform"));
        if (svc) {
            CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("die-tempature"),
                                                             kCFAllocatorDefault, 0);
            if (prop) {
                if (CFGetTypeID(prop) == CFDataGetTypeID()) {
                    const UInt8 *b = CFDataGetBytePtr((CFDataRef)prop);
                    if (CFDataGetLength((CFDataRef)prop) >= 4) {
                        int32_t v = (int32_t)(b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]);
                        double t = v / 100.0;
                        if (t > 0 && t < 150) c = t;
                    }
                }
                CFRelease(prop);
            }
            IOObjectRelease(svc);
        }
    }
    if (c != TG_TEMP_UNKNOWN) tg_record(c, TG_TEMP_UNKNOWN);
    return c;
}

void TGSensorRecordBatteryCelsius(double celsius) {
    if (celsius > 0 && celsius < 150) tg_record(TG_TEMP_UNKNOWN, celsius);
}

double TGSensorBatteryTemperature(void) {
    os_unfair_lock_lock(&g_lock);
    TGCommonProduct *cp = g_product;
    double cached = g_lastBattery;
    os_unfair_lock_unlock(&g_lock);

    // IOKit AppleSmartBattery.Temperature 优先（thermalmonitord 内实测可读，38.8°C）
    CFTypeRef p = tg_battery_prop(CFSTR("Temperature"));
    if (p) {
        if (CFGetTypeID(p) == CFNumberGetTypeID()) {
            int64_t n = 0;
            if (CFNumberGetValue((CFNumberRef)p, kCFNumberSInt64Type, &n)) {
                double c = n / 100.0;
                if (c > 0 && c < 150) {
                    CFRelease(p);
                    tg_record(TG_TEMP_UNKNOWN, c);
                    return c;
                }
            }
        }
        CFRelease(p);
    }

    // CommonProduct 兜底，同样排除 30.00°C 假值
    if (cp) {
        double raw = tg_fixed_temp(tg_send_int(cp, @selector(gasGaugeBatteryTemperature)));
        if (raw != TG_TEMP_UNKNOWN && fabs(raw - 30.0) > 0.5) {
            tg_record(TG_TEMP_UNKNOWN, raw);
            return raw;
        }
    }
    return cached;
}

#pragma mark - 充电状态

BOOL TGSensorIsPluggedIn(void) {
    return tg_battery_bool(CFSTR("ExternalConnected"), NO);
}

BOOL TGSensorIsCharging(void) {
    if (!TGSensorIsPluggedIn()) return NO;
    // IsCharging 在「插电但已停充」时为 false —— 曲线此时不该继续压功率
    return tg_battery_bool(CFSTR("IsCharging"), YES);
}

#pragma mark - 充电瓦数

// AdapterDetails 结构（iOS 12+，字段随机型有增减，全部按可选处理）：
//   Watts / Voltage(mV) / Current(mA) / Description / FamilyCode / PMUConfiguration
static double tg_adapter_watts(CFStringRef key) {
    CFTypeRef p = tg_battery_prop(key);
    if (!p) return TG_WATT_UNKNOWN;
    double watts = TG_WATT_UNKNOWN;
    if (CFGetTypeID(p) == CFDictionaryGetTypeID()) {
        CFDictionaryRef d = (CFDictionaryRef)p;
        CFTypeRef w = CFDictionaryGetValue(d, CFSTR("Watts"));
        double v = 0;
        if (w && CFGetTypeID(w) == CFNumberGetTypeID() &&
            CFNumberGetValue((CFNumberRef)w, kCFNumberDoubleType, &v) && v > 0) {
            watts = v;
        } else {
            double volt = 0, cur = 0;
            CFTypeRef vv = CFDictionaryGetValue(d, CFSTR("Voltage"));
            CFTypeRef cc = CFDictionaryGetValue(d, CFSTR("Current"));
            if (vv && CFNumberGetValue((CFNumberRef)vv, kCFNumberDoubleType, &volt) &&
                cc && CFNumberGetValue((CFNumberRef)cc, kCFNumberDoubleType, &cur) &&
                volt > 0 && cur > 0) {
                watts = volt * cur / 1e6;    // mV * mA → W
            }
        }
    }
    CFRelease(p);
    return watts;
}

double TGSensorNegotiatedWatts(void) {
    double w = tg_adapter_watts(CFSTR("AdapterDetails"));
    if (w == TG_WATT_UNKNOWN) w = tg_adapter_watts(CFSTR("AppleRawAdapterDetails"));
    return w;
}

// 协商电压（V）。InputCurrentLimit 是按输入侧电流算的，所以换算瓦数必须用
// 充电器实际电压，不能写死 5V —— 9V 档下按 5V 算会把限流值放大 1.8 倍，
// 结果等于没限住。
double TGSensorAdapterVolts(void) {
    CFStringRef keys[2] = { CFSTR("AdapterDetails"), CFSTR("AppleRawAdapterDetails") };
    for (int i = 0; i < 2; i++) {
        CFTypeRef p = tg_battery_prop(keys[i]);
        if (!p) continue;
        double mv = 0;
        if (CFGetTypeID(p) == CFDictionaryGetTypeID()) {
            CFTypeRef v = CFDictionaryGetValue((CFDictionaryRef)p, CFSTR("Voltage"));
            if (v && CFGetTypeID(v) == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &mv);
        }
        CFRelease(p);
        if (mv > 3000 && mv < 30000) return mv / 1000.0;   // 3–30V 合理区间
    }
    return TG_WATT_UNKNOWN;
}

double TGSensorInputWatts(void) {
    // 返回「真正在流动的功率」，不是充电器协商能力。
    // 之前先返回协商瓦数（15W），导致面板「实际输入」长期显示 15W，
    // 而真实电流只有几百 mA（约 2–3W），会误导判断。
    double volt = 0, cur = 0;

    CFTypeRef vp = tg_battery_prop(CFSTR("Voltage"));
    if (vp && CFGetTypeID(vp) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)vp, kCFNumberDoubleType, &volt);
    if (vp) CFRelease(vp);

    // InstantAmperage 带符号（放电为负），充电时取绝对值
    CFTypeRef ap = tg_battery_prop(CFSTR("InstantAmperage"));
    if (ap && CFGetTypeID(ap) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)ap, kCFNumberDoubleType, &cur);
    if (ap) CFRelease(ap);

    if (cur < 0) cur = -cur;

    if (volt > 1000 && cur > 1) {
        double w = volt * cur / 1e6;      // mV * mA → W
        if (w > 0.01 && w < 200) return w;
    }

    // 读不到电流时再退回协商瓦数
    return TGSensorNegotiatedWatts();
}


#pragma mark - 安全阀

BOOL TGSafeValveOpen(void) {
    TGConfig *cfg = TGConfig.shared;
    if (!cfg.safeValve) return NO;

    double die = TGSensorDieTemperature();
    if (die == TG_TEMP_UNKNOWN) return YES;            // 读不到 → 保守放行
    int64_t age;
    os_unfair_lock_lock(&g_lock);
    age = tg_now_ms() - g_lastStampMs;
    os_unfair_lock_unlock(&g_lock);
    if (age > 15000) return YES;                       // 数据过期 → 保守放行
    return die >= cfg.safeValveC;
}

// 屏幕亮度。优先用 CoreBrightness 的 BrightnessSystemClient（nits），
// 失败再退回 AppleCLCD2 的 IOMFBBrightnessLevel / Brightness_Scale。
// 返回：nits 值（>0）；-1 表示读不到。
double TGSensorScreenBrightness(void) {
    @try {
        static Class gCB = Nil;
        static id gClient = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            void *h = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
                             RTLD_NOW);
            if (h) {
                gCB = NSClassFromString(@"BrightnessSystemClient");
                if (gCB) gClient = [[gCB alloc] init];
            }
        });
        if (gClient) {
            SEL cs = NSSelectorFromString(@"copyPropertyForKey:");
            if ([gClient respondsToSelector:cs]) {
                id (*fn)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
                id v = fn(gClient, cs, @"DisplayBrightness");
                if ([v isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *d = v;
                    id nits = d[@"Nits"];
                    id cap  = d[@"NitsCap"];
                    if ([nits isKindOfClass:[NSNumber class]]) {
                        double n = [nits doubleValue];
                        if (n > 0.5) return n;
                        // Nits 为 0 时用 Brightness（0~1 相对值）× 上限
                        id br = d[@"Brightness"];
                        if ([br isKindOfClass:[NSNumber class]] && [br doubleValue] > 0.001) {
                            double c = [cap isKindOfClass:[NSNumber class]] ? [cap doubleValue] : 0;
                            if (c > 0) return [br doubleValue] * c;
                        }
                        return 0;      // 真的是 0（屏幕熄灭或最低）
                    }
                }
            }
        }
    } @catch (NSException *e) {}

    // 兜底：AppleCLCD2
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                   IOServiceMatching("AppleCLCD2"));
    if (svc) {
        double level = -1, scale = -1;
        CFTypeRef lv = IORegistryEntryCreateCFProperty(svc, CFSTR("IOMFBBrightnessLevel"),
                                                       kCFAllocatorDefault, 0);
        CFTypeRef sc = IORegistryEntryCreateCFProperty(svc, CFSTR("Brightness_Scale"),
                                                       kCFAllocatorDefault, 0);
        if (lv && CFGetTypeID(lv)==CFNumberGetTypeID())
            CFNumberGetValue((CFNumberRef)lv, kCFNumberDoubleType, &level);
        if (sc && CFGetTypeID(sc)==CFNumberGetTypeID())
            CFNumberGetValue((CFNumberRef)sc, kCFNumberDoubleType, &scale);
        if (lv) CFRelease(lv);
        if (sc) CFRelease(sc);
        IOObjectRelease(svc);
        if (level >= 0 && scale > 0) return level * 254.4 / scale;   // 折算成 nits
        if (level >= 0) return level;
    }
    return -1;
}

// 一次性探测：找出系统里真正的亮度属性来源
NSArray *TGBrightProbe(void) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        void *h = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
                         RTLD_NOW);
        if (!h) { [out addObject:@"CoreBrightness 打不开"]; return out; }
        Class cls = NSClassFromString(@"BrightnessSystemClient");
        if (!cls) { [out addObject:@"无 BrightnessSystemClient"]; return out; }

        // 列出方法，找出正确的读取入口
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cls, &n);
        for (unsigned int i = 0; i < n && i < 120; i++) {
            NSString *sel = NSStringFromSelector(method_getName(ms[i]));
            NSString *low = sel.lowercaseString;
            if ([low containsString:@"bright"] || [low containsString:@"nits"] ||
                [low containsString:@"property"] || [low containsString:@"display"] ||
                [low containsString:@"backlight"])
                [out addObject:[@"METHOD " stringByAppendingString:sel]];
        }
        if (ms) free(ms);

        id client = [[cls alloc] init];
        SEL cs = NSSelectorFromString(@"copyPropertyForKey:");
        id (*fn)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
        for (NSString *k in @[@"DisplayBrightness", @"CBDisplayBrightness",
                              @"DisplayNits", @"Nits", @"backlightLevel",
                              @"Brightness", @"DisplayBrightnessFactor"]) {
            @try {
                id v = [client respondsToSelector:cs] ? fn(client, cs, k) : nil;
                NSString *desc = @"nil";
                if ([v isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *d = v;
                    desc = [NSString stringWithFormat:@"dict Nits=%@ Brightness=%@ Cap=%@",
                            d[@"Nits"], d[@"Brightness"], d[@"NitsCap"]];
                } else if (v) desc = [v description];
                [out addObject:[NSString stringWithFormat:@"KEY %@ -> %@", k, desc]];
            } @catch (NSException *e) { [out addObject:[NSString stringWithFormat:@"KEY %@ 异常", k]]; }
        }
    } @catch (NSException *e) { [out addObject:@"异常"]; }
    return out;
}
