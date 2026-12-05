//
//  TGRootListController.m —— 设置面板
//
//  两件事：
//   1) 任何开关变化 → 发 Darwin 通知让 thermalmonitord 里的 dylib 原地 reload
//   2) 两个按钮：实时状态（读状态文件）、曲线预览（本地复算，不依赖设备状态）
//
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

// 纯 C 的曲线/记录核心，与 tweak 侧共用同一份实现。
// 必须在 @implementation 之前包含：把 #include 放在 @implementation 内部，
// 严格模式的 clang 会报 "missing '@end'"（本地宽松编译器不报，CI 会报）。
#include "TGHistoryCore.h"

// dylib 跑在 thermalmonitord 里，沙盒禁止写 /var/mobile，
// 状态实际写在 root 域（dylib 已把该文件 chmod 0644、父目录 0711）。
#define TG_STATUS_PATH_ROOT @"/var/root/Library/Preferences/com.noct.thermalguard.status.plist"
#define TG_STATUS_PATH      @"/var/mobile/Library/Preferences/com.noct.thermalguard.status.plist"

static NSDictionary *tg_status_dict(void) {
    // Settings 进程读不了 /var/mobile/Library/Preferences 下的文件（沙盒），
    // 但它可以走 cfprefsd —— CFPreferences 通道不受文件沙盒限制。
    // 三层：cfprefsd 全量 → 文件（旧路径）→ cfprefsd 逐键兜底。
    CFStringRef dom = CFSTR("com.noct.thermalguard.status");
    CFArrayRef keys = CFPreferencesCopyKeyList(dom, kCFPreferencesCurrentUser,
                                               kCFPreferencesCurrentHost);
    if (keys) {
        CFDictionaryRef d = CFPreferencesCopyMultiple(keys, dom, kCFPreferencesCurrentUser,
                                                      kCFPreferencesCurrentHost);
        CFRelease(keys);
        if (d && CFDictionaryGetCount(d) > 0) {
            return (__bridge_transfer NSDictionary *)d;
        }
        if (d) CFRelease(d);
    }

    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:TG_STATUS_PATH];
    if (!file) file = [NSDictionary dictionaryWithContentsOfFile:TG_STATUS_PATH_ROOT];
    if (file) return file;

    // 最后兜底：逐键取（CopyMultiple 在某些系统版本上返回 NULL）
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"version", @"updated", @"guardReason", @"guardTripped",
                          @"history", @"events", @"throttleActive", @"antiDim",
                          @"curveActive", @"allowedMHz", @"dieC", @"batteryC"]) {
        CFPropertyListRef v = CFPreferencesCopyValue((__bridge CFStringRef)k, dom,
                                                     kCFPreferencesCurrentUser,
                                                     kCFPreferencesCurrentHost);
        if (v) m[k] = (__bridge_transfer id)v;
    }
    return m.count ? m : nil;
}

// 诊断：面板到底看到了什么（读不到时显示，避免瞎猜）
static NSString *tg_status_debug(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableString *s = [NSMutableString string];
    for (NSString *p in @[TG_STATUS_PATH, TG_STATUS_PATH_ROOT]) {
        BOOL exists = [fm fileExistsAtPath:p];
        NSDictionary *attr = exists ? [fm attributesOfItemAtPath:p error:NULL] : nil;
        [s appendFormat:@"%@\n  存在=%@ 大小=%@\n",
            p, exists ? @"是" : @"否",
            attr ? [NSString stringWithFormat:@"%@", attr[NSFileSize]] : @"-"];
    }
    return s;
}
#define TG_DEFAULTS     @"com.noct.thermalguard"
#define TG_HISTORY_PATH @"/var/mobile/Library/Preferences/com.noct.thermalguard.history.plist"

@interface TGRootListController : PSListController
@end

@implementation TGRootListController

// 关键：PSListController 不会自动加载 Root.plist，必须显式实现。
// 少了这个方法，设置里能看到条目，但点进去是空白页（正是这次排障踩到的坑）。
// 面板里显示真实版本，避免 footer 写死后让人误判是否更新
- (void)tg_stampVersionIntoFooter {
    // 真实版本来自 dylib 写进状态文件的 version 字段
    NSString *ver = tg_status_dict()[@"version"];
    if (ver.length == 0)
        ver = [[NSBundle bundleForClass:[self class]] infoDictionary][@"CFBundleShortVersionString"];
    if (ver.length == 0) ver = @"?";
    for (PSSpecifier *sp in _specifiers) {
        NSString *label = sp.properties[@"label"];
        if ([label isEqualToString:@"总开关"]) {
            [sp setProperty:[NSString stringWithFormat:
                @"ThermalGuard %@　本机执行层：L4（充电 IC 不接受用户态写入，故不提供充电限流）", ver]
                     forKey:@"footerText"];
            break;
        }
    }
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        [self tg_stampVersionIntoFooter];
    }
    return _specifiers;
}

// 面板显示值必须与磁盘一致。
// iOS 的 PSListController 会缓存 specifier 的显示值；如果外部（dylib 恢复、
// 命令行 defaults）改过偏好，面板仍显示旧值，用户一拨动就会把旧值写回去，
// 看起来像"设置自己变回去了"。每次进入页面强制重载一遍。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 清掉旧版本遗留的诊断键（CFPreferences 里 NULL = 删除该键）
    static BOOL cleaned = NO;
    if (!cleaned) {
        cleaned = YES;
        CFPreferencesSetAppValue(CFSTR("sb_diag"), NULL,
                                 CFSTR("com.noct.thermalguard.status"));
        CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard.status"));
    }
    _specifiers = nil;
    [self reloadSpecifiers];
}

// 显式写进 com.noct.thermalguard 并立刻同步。
// PSListController 默认写盘会按 specifier 的 defaults 走，实测偶发不落盘
// （表现为开关弹回或改了不生效），这里再补一次可靠写入。
//
// 「总开关」enabled 从 1.0.49 起改成**批量开关**：
// 拨它 = 把所有功能开关一次性写成同一个值，而不是让其他开关依赖它。
// 这样每个功能开关单独拨都能立刻生效，总开关只是省事的斜杠键。
static NSArray<NSString *> *tg_batch_keys(void) {
    return @[@"antiThrottle", @"antiDim", @"chargeCurve",
             @"blockPasteBanner", @"historyEnabled", @"keepSafeValve"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *k = specifier.properties[@"key"];
    if (k.length) {
        CFPreferencesSetAppValue((__bridge CFStringRef)k,
                                 (__bridge CFPropertyListRef)value,
                                 CFSTR("com.noct.thermalguard"));
        // 总开关 → 批量写所有功能开关
        if ([k isEqualToString:@"enabled"]) {
            BOOL on = [value boolValue];
            for (NSString *bk in tg_batch_keys()) {
                CFPreferencesSetAppValue((__bridge CFStringRef)bk,
                                         (__bridge CFPropertyListRef)@(on),
                                         CFSTR("com.noct.thermalguard"));
            }
        }
        CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard"));
    }
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noct.thermalguard/settingsChanged"), NULL, NULL, YES);
    // 批量写之后要把界面刷新，否则其他开关还显示旧状态
    if ([k isEqualToString:@"enabled"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadSpecifiers]; });
    }
    NSLog(@"[ThermalGuard] %@ = %@", k, value);
}

#pragma mark - 选项选择（替代 iOS 16 上不可用的 PSListItemsCell）


- (void)tg_presentChoices:(NSArray<NSString *> *)titles
                   values:(NSArray *)values
                    title:(NSString *)title
                  current:(NSInteger)current
                  handler:(void (^)(NSInteger idx))handler {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                             message:nil
                             preferredStyle:UIAlertControllerStyleActionSheet];
    [titles enumerateObjectsUsingBlock:^(NSString *t, NSUInteger i, BOOL *stop) {
        UIAlertAction *act = [UIAlertAction actionWithTitle:t
            style:(i == (NSUInteger)current ? UIAlertActionStyleDefault : UIAlertActionStyleDefault)
            handler:^(UIAlertAction *x) { handler(i); }];
        [a addAction:act];
        (void)values;
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:a animated:YES completion:nil];
}


#pragma mark - 直接读硬件（面板跑在 Settings 进程，有 no-sandbox 权限）

// 从 IOKit 直接读电池属性，不依赖 thermalmonitord 写状态文件
// （thermalmonitord 是沙盒进程，它在 iOS 16 上写文件会被 sandbox 拦截）
static BOOL tg_battery_prop(CFStringRef key, int64_t *out) {
    io_service_t svc = IOServiceGetMatchingService(kIOMasterPortDefault,
                                                   IOServiceMatching("AppleSmartBattery"));
    if (!svc) return NO;
    CFTypeRef v = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
    IOObjectRelease(svc);
    if (!v) return NO;
    BOOL ok = NO;
    CFTypeID tid = CFGetTypeID(v);
    if (tid == CFNumberGetTypeID()) {
        ok = CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, out);
    } else if (tid == CFBooleanGetTypeID()) {
        // ExternalConnected / IsCharging 这类是布尔
        *out = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
        ok = YES;
    }
    CFRelease(v);
    return ok;
}

// IOHID 用户态温度（真机实测校准）：
// 注意 T00Z 是恒定参考值（永远 51.9°C），不能当温度用。
// 真实 SoC 结温在 T01b~T05b（各 CPU 核心）和 T01d~T05d（周边），
// 取核心传感器最大值作为 SoC 结温，跑分时会实时爬升。
// 电池温度另从 AppleSmartBattery 读。
static double tg_hid_temperature(void) {
    typedef void *(*create_fn)(CFAllocatorRef);
    typedef CFArrayRef (*copy_services_fn)(void *);
    typedef CFTypeRef (*copy_prop_fn)(void *, CFStringRef);
    typedef CFTypeRef (*copy_event_fn)(void *, int64_t, int32_t, int32_t);
    typedef double (*get_float_fn)(CFTypeRef, int32_t);

    create_fn create = (create_fn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    copy_services_fn copyServices = (copy_services_fn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    copy_prop_fn copyProperty = (copy_prop_fn)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyProperty");
    copy_event_fn copyEvent = (copy_event_fn)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyEvent");
    get_float_fn getFloat = (get_float_fn)dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    if (!create || !copyServices || !copyEvent || !getFloat) return -1;

    void *client = create(kCFAllocatorDefault);
    if (!client) return -1;

    double tdie = -1;    // T00Z
    double bestT0 = -1;  // T0x 最大值
    CFArrayRef services = copyServices(client);
    if (services) {
        CFIndex n = CFArrayGetCount(services);
        for (CFIndex i = 0; i < n; i++) {
            void *svc = (void *)CFArrayGetValueAtIndex(services, i);
            if (!svc) continue;
            CFStringRef prod = copyProperty ? (CFStringRef)copyProperty(svc, CFSTR("Product")) : NULL;
            char name[128] = {0};
            BOOL isCore = NO;
            if (prod && CFGetTypeID(prod) == CFStringGetTypeID()) {
                CFStringGetCString(prod, name, sizeof(name), kCFStringEncodingUTF8);
                // 精确匹配 "T0xb" 形式的传感器（T01b~T05b，CPU 核心温度）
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
            if (v <= 0 || v >= 150) continue;
            if (v > bestT0) bestT0 = v;
            (void)tdie;
        }
        CFRelease(services);
    }
    CFRelease(client);
    return bestT0 > 0 ? bestT0 : -1;
}

// SoC 结温：先试 AppleARMPlatform 的 die-tempature，
// 再退到 IOHIDEventSystemClient 的传感器（面板进程有 no-sandbox，通常能读）
static double tg_die_temp_direct(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMasterPortDefault,
                                                   IOServiceMatching("AppleARMPlatform"));
    if (svc) {
        CFTypeRef prop = IORegistryEntryCreateCFProperty(svc, CFSTR("die-tempature"),
                                                         kCFAllocatorDefault, 0);
        IOObjectRelease(svc);
        if (prop) {
            double t = -1;
            if (CFGetTypeID(prop) == CFDataGetTypeID()) {
                const UInt8 *b = CFDataGetBytePtr((CFDataRef)prop);
                if (CFDataGetLength((CFDataRef)prop) >= 4) {
                    int32_t v = (int32_t)(b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]);
                    double c = v / 100.0;
                    if (c > 0 && c < 150) t = c;
                }
            }
            CFRelease(prop);
            if (t > 0) return t;
        }
    }
    return tg_hid_temperature();
}

#pragma mark - 曲线复算（与 tweak 里的 TGCurve.c 完全同一模型）

static double tgNum(NSDictionary *d, NSString *k, double def) {
    id v = d[k];
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSString class]]) {
        NSScanner *s = [NSScanner scannerWithString:v];
        double out = 0;
        if ([s scanDouble:&out] && out != 0) return out;
    }
    return def;
}

- (void)previewCurve:(id)sender {
    NSDictionary *st = tg_status_dict();
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist"];

    double startC = tgNum(prefs, @"chargeStartCelsius", 30.0);
    double stopC  = tgNum(prefs, @"chargeStopCelsius", 43.0);
    double floorW = tgNum(prefs, @"chargeFloorWatt", 15.0);
    double fullW  = tgNum(prefs, @"chargeFullWatt", 0.0);
    if (fullW <= 0) fullW = tgNum(st, @"charge_negotiatedW", 27.0);
    if (fullW <= 0) fullW = 27.0;
    if (stopC <= startC) stopC = startC + 0.5;
    if (floorW < 15.0) floorW = 15.0;
    if (floorW > fullW) floorW = fullW;

    NSMutableString *rows = [NSMutableString string];
    [rows appendFormat:@"满速 %.0fW @ ≤%.1f°C\n地板 %.0fW @ ≥%.1f°C\n\n", fullW, startC, floorW, stopC];
    for (double t = startC - 2; t <= stopC + 2.001; t += 1.0) {
        double w;
        if (t <= startC) w = fullW;
        else if (t >= stopC) w = floorW;
        else {
            double f = (t - startC) / (stopC - startC);
            w = fullW - (fullW - floorW) * f;
        }
        int bars = (int)(w / 2.0);
        NSMutableString *bar = [NSMutableString string];
        for (int i = 0; i < bars; i++) [bar appendString:@"█"];
        [rows appendFormat:@"%4.1f°C  %5.1fW  %@\n", t, w, bar];
    }

    double bat = tgNum(st, @"batteryC", -999);
    if (bat > -100) [rows appendFormat:@"\n当前电池温度：%.1f°C", bat];

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"功率曲线预览"
                             message:rows
                             preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 实时状态

static NSString *TGS(NSDictionary *d, NSString *k, NSString *dflt) {
    id v = d[k];
    return v ? [v description] : dflt;
}

- (void)showStatus:(id)sender {
    NSDictionary *st = tg_status_dict();

    // —— 不依赖状态文件：直接从 IOKit 读实时硬件数据 ——
    // thermalmonitord 是沙盒进程，写文件会被拦；面板在 Settings 进程里有 no-sandbox，
    // 所以由面板自己读硬件最可靠。
    int64_t batTempRaw = 0, amperage = 0, voltage = 0, extConn = 0, isCharging = 0;
    BOOL hasBatTemp = tg_battery_prop(CFSTR("Temperature"), &batTempRaw);
    BOOL hasAmp     = tg_battery_prop(CFSTR("InstantAmperage"), &amperage);
    BOOL hasVolt    = tg_battery_prop(CFSTR("Voltage"), &voltage);
    BOOL hasExt     = tg_battery_prop(CFSTR("ExternalConnected"), &extConn);
    BOOL hasChg     = tg_battery_prop(CFSTR("IsCharging"), &isCharging);
    double dieC     = tg_die_temp_direct();

    NSString *live = [NSMutableString string];
    NSMutableString *ls = (NSMutableString *)live;
    [ls appendString:@"—— 面板直接读到的硬件数据 ——\n"];
    [ls appendFormat:@"SoC 结温：%@\n",
        dieC > 0 ? [NSString stringWithFormat:@"%.1f °C", dieC] : @"读取失败"];
    [ls appendFormat:@"电池温度：%@\n",
        hasBatTemp ? [NSString stringWithFormat:@"%.1f °C", batTempRaw / 100.0] : @"读取失败"];
    [ls appendFormat:@"充电器：%@\n", hasExt ? (extConn ? @"已连接" : @"未连接") : @"读取失败"];
    [ls appendFormat:@"充电状态：%@\n", hasChg ? (isCharging ? @"正在充电" : @"未在充电") : @"读取失败"];
    if (hasAmp && hasVolt) {
        double watts = fabs((double)amperage) * (double)voltage / 1e6;
        [ls appendFormat:@"输入功率：%.1f W（电流 %.0f mA × %.2f V）\n",
            watts, fabs((double)amperage), (double)voltage / 1000.0];
    }
    [ls appendString:@"\n"];

    NSString *msg;
    if (!st) {
        // thermalmonitord 沙盒写不了文件，拿不到 dylib 内部状态。
        // 但面板能读到实际输入功率和当前档位设定，用「设定 vs 实测」直接判断接管是否生效。
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist"];
        BOOL manualOn  = [prefs[@"chargeModeEnabled"] boolValue];
        NSInteger mode = [prefs[@"chargeMode"] integerValue];
        BOOL curveOn   = [prefs[@"chargeCurve"] boolValue];

        // 各档位目标功率（与 dylib 内 TGCharger 的梯子对应）
        double targetW = -1;
        NSString *gearName = @"自动（按温度曲线）";
        switch (mode) {
            case 1: targetW = 27.0; gearName = @"满速（机型峰值）"; break;
            case 2: targetW = 20.0; gearName = @"标准 20W";        break;
            case 3: targetW = 12.0; gearName = @"慢充 12W";        break;
            case 4: targetW = 7.5;  gearName = @"涓流 7.5W";       break;
            case 5: targetW = 2.5;  gearName = @"暂停充电 2.5W";   break;
            default: break;
        }

        double actualW = (hasAmp && hasVolt) ? fabs((double)amperage) * (double)voltage / 1e6 : -1;
        BOOL charging = hasChg && isCharging;

        NSMutableString *judge = [NSMutableString string];
        [judge appendString:@"—— 接管状态（面板推算）——\n"];
        // 本机执行层：L4 表示充电 IC 不接受用户态写入，只能压 CPU
        id actName = st[@"charge_actuatorName"];
        NSInteger actLevel = [st[@"charge_actuatorLevel"] integerValue];
        if (actLevel >= 4) {
            [judge appendString:@"本机限流能力：不支持\n"
                            @"  （充电 IC 不接受用户态写入，档位不会改变充电电流；\n"
                            @"   选任何档位都不会干扰正常充电，只是没有限流效果）\n"];
        } else if (actName) {
            [judge appendFormat:@"本机限流能力：%@\n", actName];
        }
        [judge appendFormat:@"手动档位：%@\n", manualOn ? @"已开启" : @"未开启"];
        if (manualOn) [judge appendFormat:@"当前档位：%@（目标 %.1f W）\n", gearName, targetW];
        [judge appendFormat:@"充电曲线：%@\n", curveOn ? @"已开启" : @"未开启"];

        if (!charging) {
            [judge appendString:@"\n当前未在充电 —— 无法判断限流效果。\n"
                            @"电量低于 85%% 并插上充电器后再看。\n"];
        } else if (manualOn && targetW > 0 && actualW >= 0) {
            double diff = fabs(actualW - targetW);
            BOOL effective = diff <= 3.0;  // 3W 容差
            [judge appendFormat:@"\n实测输入：%.1f W\n", actualW];
            [judge appendFormat:@"→ %@\n", effective
                ? @"✅ 限流已生效（实测接近目标）"
                : [NSString stringWithFormat:@"⚠️ 偏差 %.1f W —— 可能档位被系统拒绝（执行层 L4），或充电器不支持该档", diff]];
            if (!effective) {
                [judge appendString:@"\n说明：若执行层是 L4，本机只能靠降频代偿，无法真正限流。\n"];
            }
        } else {
            [judge appendFormat:@"\n实测输入：%@\n", actualW >= 0
                ? [NSString stringWithFormat:@"%.1f W", actualW] : @"读取失败"];
            [judge appendString:@"开「手动档位」选一个功率后，这里会判断限流是否生效。\n"];
        }

        msg = [live stringByAppendingFormat:@"\n%@", judge];
    } else {
        id die = st[@"dieC"], bat = st[@"batteryC"];
        id actual = st[@"charge_actualW"], neg = st[@"charge_negotiatedW"];
        BOOL tripped = [st[@"guardTripped"] boolValue];
        msg = [NSString stringWithFormat:@"%@机型：%@\n"
            @"模式：%@\n\n"
            @"CPU 上限：%@ MHz\n"
            @"SoC 结温：%@\n"
            @"电池温度：%@\n\n"
            @"正在充电：%@\n"
            @"曲线目标：%@（L4 下仅记录，不写充电 IC）\n"
            @"实际输入：%@\n"
            @"充电器协商：%@\n"
            @"执行层：%@（限流 %@ mA）\n\n"
            @"安全阀：%@\n"
            @"保护开关：%@",
            live,
            TGS(st, @"model", @"?"),
            [st[@"mode"] integerValue] == 0 ? @"平衡" :
                ([st[@"mode"] integerValue] == 1 ? @"满血" : @"充电优先"),
            TGS(st, @"allowedMHz", @"?"),
            die ? [NSString stringWithFormat:@"%.1f °C", [die doubleValue]] : @"读取失败",
            bat ? [NSString stringWithFormat:@"%.1f °C", [bat doubleValue]] : @"读取失败",
            [st[@"charging"] boolValue] ? @"是" : @"否",
            st[@"curveTargetW"] ? [NSString stringWithFormat:@"%.1f W", [st[@"curveTargetW"] doubleValue]] : @"未运行",
            actual ? [NSString stringWithFormat:@"%.1f W", [actual doubleValue]] : @"读取失败",
            neg ? [NSString stringWithFormat:@"%.1f W", [neg doubleValue]] : @"读取失败",
            TGS(st, @"charge_actuatorName", @"未探测"),
            TGS(st, @"charge_appliedMA", @"0"),
            [st[@"valveOpen"] boolValue] ? @"OPEN（已交还系统）" : @"CLOSED（接管中）",
            tripped ? [NSString stringWithFormat:@"TRIPPED — %@", TGS(st, @"guardReason", @"?")]
                    : @"正常（接管中）"];
    }

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"ThermalGuard"
                             message:msg
                             preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 保护开关

- (void)showGuardStatus:(id)sender {
    NSDictionary *st = tg_status_dict();
    NSString *msg;
    if (!st) {
        msg = [NSString stringWithFormat:
            @"还没有状态数据。\n\n插件侧状态文件：\n%@\n"
            @"若两处都为「存在=否」，说明守护进程没在写状态；\n"
            @"若存在但仍读不到，把这段发给我即可定位。", tg_status_debug()];
    } else {
        BOOL tripped = [st[@"guardTripped"] boolValue];
        NSInteger fails = [st[@"guardFails"] integerValue];
        NSInteger misses = [st[@"guardMisses"] integerValue];
        NSInteger trips = [st[@"guardTripCount"] integerValue];
        msg = [NSString stringWithFormat:
            @"状态：%@\n"
            @"原因：%@\n"
            @"累计跳闸：%ld 次\n\n"
            @"连续写失败：%ld 次\n"
            @"连续读温失败：%ld 次\n\n"
            @"%@",
            tripped ? @"已跳闸（交还系统）" : @"正常（接管中）",
            TGS(st, @"guardReason", @"?"),
            (long)trips, (long)fails, (long)misses,
            tripped ? @"温度类原因会在冷却后自动恢复；写入失败与手动关闭需要点「清除跳闸」。" : @""];
    }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"保护开关"
                             message:msg
                             preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)clearGuardTrip:(id)sender {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"恢复接管？"
                             message:@"将清除全部跳闸原因。若原因是温度过高，机器还很热的话会立刻再次跳闸。"
                             preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"恢复接管"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *act) {
        // 一次性请求：dylib 读到 true 后自行清除，避免重复触发
        NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:
            @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist"] ?: [NSMutableDictionary dictionary];
        prefs[@"guardClearRequest"] = @YES;
        [prefs writeToFile:@"/var/mobile/Library/Preferences/com.noct.thermalguard.plist" atomically:YES];
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.noct.thermalguard/settingsChanged"), NULL, NULL, YES);
        // 立刻把请求位清掉，dylib 下次 reload 时读到的是 false
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSMutableDictionary *p2 = [NSMutableDictionary dictionaryWithContentsOfFile:
                @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist"];
            if (p2[@"guardClearRequest"]) {
                p2[@"guardClearRequest"] = @NO;
                [p2 writeToFile:@"/var/mobile/Library/Preferences/com.noct.thermalguard.plist" atomically:YES];
            }
        });
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 温控记录

static void tg_load_ring(TGHistRing *r) {
    tg_hist_init(r);
    NSArray *arr = [NSArray arrayWithContentsOfFile:TG_HISTORY_PATH];
    if (![arr isKindOfClass:[NSArray class]]) return;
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
        tg_hist_push(r, &s);
    }
}

// 把状态里的 history 数组（"ts|bat|die|allowed|chg|valve|guard"）渲染成文本报告
- (NSString *)tg_reportFromSamples:(NSArray *)samples {
    NSMutableArray<NSNumber *> *bats = [NSMutableArray array];
    double batMin = 999, batMax = -999, dieMin = 999, dieMax = -999;
    long long tFirst = 0, tLast = 0;
    NSInteger chargingCnt = 0, valveCnt = 0;

    for (NSString *line in samples) {
        if (![line isKindOfClass:[NSString class]]) continue;
        NSArray *f = [line componentsSeparatedByString:@"|"];
        if (f.count < 7) continue;
        long long ts = [f[0] longLongValue];
        double bat = [f[1] doubleValue], die = [f[2] doubleValue];
        BOOL chg = [f[4] intValue] != 0;
        BOOL valve = [f[5] intValue] != 0;
        if (tFirst == 0) tFirst = ts;
        tLast = ts;
        if (bat > -1) {
            [bats addObject:@(bat)];
            if (bat < batMin) batMin = bat;
            if (bat > batMax) batMax = bat;
        }
        if (die > -1) {
            if (die < dieMin) dieMin = die;
            if (die > dieMax) dieMax = die;
        }
        if (chg) chargingCnt++;
        if (valve) valveCnt++;
    }

    long long span = tLast - tFirst;
    NSString *spark = [self tg_sparkline:bats];
    return [NSString stringWithFormat:
        @"共 %lu 个样本，跨度 %lld 分 %lld 秒\n\n"
        @"电池温度：%.1f – %.1f °C\n"
        @"SoC 结温：%.1f – %.1f °C\n"
        @"充电样本：%ld 个\n"
        @"安全阀触发：%ld 个\n\n"
        @"电池温度走势（左旧右新）\n%@",
        (unsigned long)samples.count, span / 60, span % 60,
        batMin > 900 ? 0 : batMin, batMax < -900 ? 0 : batMax,
        dieMin > 900 ? 0 : dieMin, dieMax < -900 ? 0 : dieMax,
        (long)chargingCnt, (long)valveCnt, spark];
}

- (NSString *)tg_sparkline:(NSArray<NSNumber *> *)values {
    if (values.count == 0) return @"（无温度数据）";
    const char *levels = " .:-=+*#%@";
    int n = (int)strlen(levels);
    double lo = 999, hi = -999;
    for (NSNumber *v in values) { double d = v.doubleValue; if (d < lo) lo = d; if (d > hi) hi = d; }
    if (hi - lo < 0.5) { hi = lo + 1.0; }
    NSMutableString *out = [NSMutableString string];
    NSUInteger step = values.count > 60 ? values.count / 60 : 1;
    for (NSUInteger i = 0; i < values.count; i += step) {
        double d = values[i].doubleValue;
        int idx = (int)((d - lo) / (hi - lo) * (n - 1));
        if (idx < 0) idx = 0;
        if (idx >= n) idx = n - 1;
        [out appendFormat:@"%c", levels[idx]];
    }
    return out;
}

- (void)showHistory:(id)sender {
    TGHistRing ring;
    tg_load_ring(&ring);

    int n = tg_hist_count(&ring);
    NSString *msg;

    // dylib 写不了 /var/mobile 的历史文件，所以样本随状态一起写到 root 域。
    // 历史文件为空时改用状态里的 history 数组渲染。
    NSArray *samples = tg_status_dict()[@"history"];
    if (n == 0 && samples.count > 0) {
        msg = [self tg_reportFromSamples:samples];
    } else if (n == 0) {
        msg = @"还没有记录。\n\n记录由 thermalmonitord 侧按 30 秒一个样本写入。\n如果一直是空的，说明总开关没开或插件未加载。";
    } else {
        TGHistStats st;
        tg_hist_stats(&ring, &st);
        char span[32];
        tg_hist_span_text(tg_hist_span_seconds(&ring), span, sizeof(span));

        char sparkBat[64], sparkW[64];
        tg_hist_sparkline(&ring, 0, 'b', " .:-=+*#%@", 0, 0, sparkBat, sizeof(sparkBat));
        tg_hist_sparkline(&ring, 0, 'a', " .:-=+*#%@", 0, 0, sparkW, sizeof(sparkW));

        msg = [NSString stringWithFormat:
            @"样本 %d 条，跨度 %s\n\n"
            @"电池温度\n%s\n低 %.1f / 均 %.1f / 高 %.1f °C\n\n"
            @"实际功率\n%s\n低 %.1f / 均 %.1f / 高 %.1f W\n\n"
            @"充电样本 %d / 被限流 %d\n"
            @"安全阀 %d / 保护跳闸 %d",
            n, span,
            sparkBat, st.minBatC, st.avgBatC, st.maxBatC,
            sparkW, st.minActualW, st.avgActualW, st.maxActualW,
            st.chargeSamples, st.limitedSamples,
            st.valveSamples, st.guardSamples];
    }

    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"温控记录"
                             message:msg
                             preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)exportHistory:(id)sender {
    TGHistRing ring;
    tg_load_ring(&ring);
    int n = tg_hist_count(&ring);
    if (n == 0) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"没有数据"
                                 message:@"先启用记录并等几个采样点。"
                                 preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }

    NSMutableString *csv = [NSMutableString string];
    [csv appendFormat:@"%s\n", tg_hist_csv_header()];
    char row[256];
    int written = 0;
    for (int i = 0; i < n; i++) {
        TGHistSample s;
        if (!tg_hist_at(&ring, i, &s)) continue;
        if (tg_hist_csv_row(&s, row, sizeof(row)) > 0) {
            [csv appendFormat:@"%s\n", row];
            written++;
        }
    }

    NSString *path = @"/var/mobile/Library/Preferences/com.noct.thermalguard.history.csv";
    NSError *err = nil;
    BOOL ok = [csv writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];

    NSString *msg = ok
        ? [NSString stringWithFormat:@"已导出 %d 行到：\n%@\n\n用 Filza 或爱思助手打开这个路径即可取出。", written, path]
        : [NSString stringWithFormat:@"导出失败：%@", err.localizedDescription];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"导出 CSV"
                             message:msg
                             preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)clearHistory:(id)sender {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"清空记录？"
                             message:@"将删除全部历史样本，不可恢复。"
                             preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"清空"
                                          style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *act) {
        [[NSFileManager defaultManager] removeItemAtPath:TG_HISTORY_PATH error:NULL];
        [[NSFileManager defaultManager] removeItemAtPath:
            @"/var/mobile/Library/Preferences/com.noct.thermalguard.history.csv" error:NULL];
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.noct.thermalguard/settingsChanged"), NULL, NULL, YES);
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:a animated:YES completion:nil];
}

@end

#pragma mark - 档位选择子页面

// 「档位」点进去的子页面：每个档位一行，当前档位前面显示 ✅。
// 用独立的 PSListController 子类，避免在主面板里动态改 label 那种脆弱做法。
@interface TGModeListController : PSListController
@end

@implementation TGModeListController

static NSArray<NSString *> *tgGearTitles(void) {
    return @[@"自动（按温度曲线）", @"满速（机型峰值）", @"标准 20W",
             @"慢充 12W", @"涓流 7.5W", @"暂停充电 2.5W"];
}

- (NSInteger)tg_currentGear {
    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("chargeMode"),
                                                    CFSTR("com.noct.thermalguard"));
    NSInteger g = v ? (NSInteger)[(__bridge NSNumber *)v integerValue] : 0;
    if (v) CFRelease(v);
    return g;
}

- (void)tg_setGear:(NSInteger)g {
    CFPreferencesSetAppValue(CFSTR("chargeMode"), (__bridge CFPropertyListRef)@(g),
                             CFSTR("com.noct.thermalguard"));
    CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard"));
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noct.thermalguard/settingsChanged"), NULL, NULL, YES);
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *arr = [NSMutableArray array];
        NSArray<NSString *> *titles = tgGearTitles();
        NSInteger cur = [self tg_currentGear];
        for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
            NSString *t = (i == cur) ? [@"✅ " stringByAppendingString:titles[i]] : titles[i];
            PSSpecifier *sp = [PSSpecifier preferenceSpecifierNamed:t
                                                             target:self
                                                                set:nil
                                                                get:nil
                                                             detail:nil
                                                               cell:PSButtonCell
                                                               edit:nil];
            sp.buttonAction = @selector(tg_tapGear:);
            [sp setProperty:@(i) forKey:@"gear"];
            [arr addObject:sp];
        }
        _specifiers = arr;
    }
    return _specifiers;
}

- (void)tg_tapGear:(PSSpecifier *)specifier {
    NSNumber *g = specifier.properties[@"gear"];
    if (!g) return;
    [self tg_setGear:g.integerValue];
    // 重建列表，让 ✅ 移到新档位
    _specifiers = nil;
    [self reloadSpecifiers];
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"档位";
}

@end

#pragma mark - 数值选择子页面（替代 PSEditTextCell）

// 通用：点开一个列表，从预设值里选，当前值带 ✅。
// 用法：Root.plist 里用 PSLinkCell，detail 填对应子类，key 填偏好键名。
@interface TGNumberListController : PSListController
- (NSString *)prefKey;          // 子类覆盖
- (NSArray<NSNumber *> *)choices;  // 子类覆盖
- (NSString *)titleForValue:(NSInteger)v;  // 子类覆盖
@end

@implementation TGNumberListController

- (NSString *)prefKey { return @""; }
- (NSArray<NSNumber *> *)choices { return @[]; }
- (NSString *)titleForValue:(NSInteger)v { return [@(v) stringValue]; }

- (NSInteger)tg_currentValue {
    CFPropertyListRef ref = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)[self prefKey], CFSTR("com.noct.thermalguard"));
    NSInteger v = ref ? (NSInteger)[(__bridge NSNumber *)ref integerValue] : 0;
    if (ref) CFRelease(ref);
    return v;
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *arr = [NSMutableArray array];
        NSInteger cur = [self tg_currentValue];
        for (NSNumber *n in [self choices]) {
            NSInteger v = n.integerValue;
            NSString *t = [self titleForValue:v];
            if (v == cur) t = [@"✅ " stringByAppendingString:t];
            PSSpecifier *sp = [PSSpecifier preferenceSpecifierNamed:t
                                                             target:self
                                                                set:nil
                                                                get:nil
                                                             detail:nil
                                                               cell:PSButtonCell
                                                               edit:nil];
            sp.buttonAction = @selector(tg_tap:);
            [sp setProperty:n forKey:@"tgValue"];
            [arr addObject:sp];
        }
        _specifiers = arr;
    }
    return _specifiers;
}

- (void)tg_tap:(PSSpecifier *)specifier {
    NSNumber *n = specifier.properties[@"tgValue"];
    if (!n) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)[self prefKey],
                             (__bridge CFPropertyListRef)n,
                             CFSTR("com.noct.thermalguard"));
    CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard"));
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noct.thermalguard/settingsChanged"), NULL, NULL, YES);
    _specifiers = nil;
    [self reloadSpecifiers];
    [self.navigationController popViewControllerAnimated:YES];
}

@end

@interface TGSafeValveController : TGNumberListController
@end
@implementation TGSafeValveController
- (NSString *)prefKey { return @"safeValveCelsius"; }
- (NSArray<NSNumber *> *)choices { return @[@60, @62, @65, @68, @70, @72, @75]; }
- (NSString *)titleForValue:(NSInteger)v {
    return [NSString stringWithFormat:@"%ld °C", (long)v];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"安全阀温度";
}
@end

@interface TGIntervalController : TGNumberListController
@end
@implementation TGIntervalController
- (NSString *)prefKey { return @"historyInterval"; }
- (NSArray<NSNumber *> *)choices { return @[@10, @15, @30, @60, @120]; }
- (NSString *)titleForValue:(NSInteger)v {
    NSInteger hours = v > 0 ? (24 * 3600 / v / 60) : 0;
    return [NSString stringWithFormat:@"%ld 秒（约 %ld 小时记录）", (long)v, (long)hours];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"采样间隔";
}
@end
