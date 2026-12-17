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

    // 最后兜底：逐键取（CopyMultiple 在某些系统版本上返回 NULL）。
    // 列表必须覆盖「查看状态」实际显示的每一个字段，否则走到这一层会显示成 ?/读取失败，
    // 而且分不清是「真没有」还是「兜底没取」。
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"version", @"updated",
                          @"model", @"hardwareMaxMHz", @"allowedMHz",
                          @"dieC", @"batteryC", @"charging", @"pluggedIn",
                          @"screenBrightness",
                          @"throttleActive", @"antiDim", @"anyFeature",
                          @"valveOpen", @"guardTripped", @"guardReason",
                          @"guardReasonMask", @"guardTripCount",
                          @"guardFails", @"guardMisses",
                          @"history", @"events"]) {
        CFPropertyListRef v = CFPreferencesCopyValue((__bridge CFStringRef)k, dom,
                                                     kCFPreferencesCurrentUser,
                                                     kCFPreferencesCurrentHost);
        if (v) m[k] = (__bridge_transfer id)v;
    }
    return m.count ? m : nil;
}

// 诊断：面板到底看到了什么（读不到时显示，避免瞎猜）
// 关键是要能看出「文件多久没更新」—— 这正是判断插件是否还在工作的依据。
static NSString *tg_status_debug(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableString *s = [NSMutableString string];
    for (NSString *p in @[TG_STATUS_PATH, TG_STATUS_PATH_ROOT]) {
        BOOL exists = [fm fileExistsAtPath:p];
        NSDictionary *attr = exists ? [fm attributesOfItemAtPath:p error:NULL] : nil;
        NSDate *mtime = attr[NSFileModificationDate];
        NSString *age = @"-";
        if (mtime) {
            double sec = -[mtime timeIntervalSinceNow];
            if (sec < 60)        age = [NSString stringWithFormat:@"%.0f 秒前", sec];
            else if (sec < 3600) age = [NSString stringWithFormat:@"%.0f 分钟前", sec / 60];
            else                 age = [NSString stringWithFormat:@"%.1f 小时前", sec / 3600];
        }
        [s appendFormat:@"%@\n  存在=%@ 大小=%@ 最后修改=%@\n",
            p, exists ? @"是" : @"否",
            attr ? [NSString stringWithFormat:@"%@", attr[NSFileSize]] : @"-",
            age];
    }
    return s;
}
#define TG_DEFAULTS     @"com.noct.thermalguard"
// 与 src/TGHistory.h 保持一致：记录存在偏好域里，不写文件。
// daemon 是沙盒进程，writeToFile 到 /var/mobile 一律失败，也 chmod 不了 /var/root，
// 唯一能落盘的是 cfprefsd —— 状态文件就是这么存的。面板同域读写。
#define TG_HISTORY_DOMAIN  CFSTR("com.noct.thermalguard.history")
#define TG_HISTORY_KEY     CFSTR("samples")

@interface TGRootListController : PSListController
@end

// 状态字典取值：没有就返回默认描述（面板多处显示用）
static NSString *TGS(NSDictionary *d, NSString *k, NSString *dflt) {
    id v = d[k];
    return v ? [v description] : dflt;
}

// 面板直接读用户配置（旧版插件状态里没有 valveEnabled 时的兜底）。
static BOOL tg_pref_bool(NSString *key, BOOL dflt) {
    id v = (__bridge_transfer id)CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, CFSTR("com.noct.thermalguard"));
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : dflt;
}

// ── 状态新鲜度 ───────────────────────────────────────────────────────
//
// dylib 的定时器 500ms 一跳、写盘节流 2 秒，所以状态文件正常只会落后几秒。
// 超过十几秒没更新，就说明插件已经不在写状态了（崩溃自锁 / 被卸载 / 没注入）。
//
// 这一段以前完全没有：文件停在 12 小时前，面板照样渲染「接管中 / 安全阀 CLOSED」，
// 看起来一切正常。2026-12-08 那次通宵没保护，用户就是这么被误导的。
#define TG_STATUS_STALE_SEC 15.0

static NSString *tg_status_age_banner(NSDictionary *st) {
    id u = st[@"updated"];
    if (!u) return @"⚠️ 状态里没有时间戳（updated），以下内容可能不是最新的\n\n";

    double ms    = [u doubleValue];
    double nowMs = [[NSDate date] timeIntervalSince1970] * 1000.0;
    double age   = (nowMs - ms) / 1000.0;
    if (age < 0 || age < TG_STATUS_STALE_SEC) return @"";

    if (age < 60.0)
        return [NSString stringWithFormat:@"⚠️ 状态已 %.0f 秒未更新\n\n", age];
    if (age < 3600.0)
        return [NSString stringWithFormat:
            @"⚠️ 状态已冻结 %.0f 分钟\n"
            @"以下内容是旧的，插件可能已经停止工作\n\n", age / 60.0];
    return [NSString stringWithFormat:
        @"⚠️ 状态已冻结 %.1f 小时\n"
        @"以下内容是旧的，插件可能已经停止工作\n\n", age / 3600.0];
}

// 状态是否已停写。下面每一处「接管中 / 已交还系统」都必须先问它：
// 插件根本没在跑的时候还写「接管中」，就是 1.0.61 之前那条自相矛盾的提示。
static BOOL tg_status_stale(NSDictionary *st) {
    return tg_status_age_banner(st).length > 0;
}

// 正文里用的「状态更新：N 秒前」。和上面的横幅分开：
// 横幅只负责报警，这一行不管新不新都给个确切数字，方便判断是否真的在刷新。
static NSString *tg_status_age_text(NSDictionary *st) {
    id u = st[@"updated"];
    if (!u) return @"时间未知";
    double age = ([[NSDate date] timeIntervalSince1970] * 1000.0 - [u doubleValue]) / 1000.0;
    if (age < 0)          return @"刚刚";
    if (age < 1.0)        return @"刚刚";
    if (age < 60.0)       return [NSString stringWithFormat:@"%.0f 秒前", age];
    if (age < 3600.0)     return [NSString stringWithFormat:@"%.0f 分钟前", age / 60.0];
    return [NSString stringWithFormat:@"%.1f 小时前", age / 3600.0];
}

// 已装包版本。
//
// 首选自己 bundle 的 Info.plist：它跟面板二进制装在同一个目录里，
// 由 deb 一起落盘，权限和路径都必然可读，且构建时已与 control 的 Version 同步。
// （1.0.62 之前这里写死 1.0.0，所以当时不能用它。）
//
// 再用 dpkg 状态库做交叉验证：/var/lib/dpkg/status 在 Settings 进程里可能被
// 沙盒拦掉，读不到时不能当成「没装」—— 这正是 1.0.62 第一版面板显示
// 1.0.60 的原因：dpkg 读失败 → 退回去读状态文件里的旧 version，
// 而状态文件是崩溃前的快照，于是把「已装 1.0.62」显示成了「1.0.60」。
static NSString *tg_installed_package_version(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // ① 同目录 Info.plist
        NSString *b = [[NSBundle bundleForClass:
                          NSClassFromString(@"TGRootListController")]
                          infoDictionary][@"CFBundleShortVersionString"];
        if (b.length) cached = b;

        // ② dpkg 状态库（读得到就以它为准，能反映「包已升级但资源未重载」）
        for (NSString *p in @[@"/var/lib/dpkg/status",
                              @"/var/jb/var/lib/dpkg/status",
                              @"/Library/dpkg/status",
                              @"/var/jb/Library/dpkg/status"]) {
            NSString *s = [NSString stringWithContentsOfFile:p
                                                    encoding:NSUTF8StringEncoding
                                                       error:NULL];
            if (!s.length) continue;
            BOOL inPkg = NO;
            for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
                if ([line hasPrefix:@"Package: "]) {
                    inPkg = [[line substringFromIndex:9]
                                isEqualToString:@"com.noct.thermalguard"];
                    continue;
                }
                if (inPkg && [line hasPrefix:@"Version: "]) {
                    NSString *v = [[line substringFromIndex:9]
                        stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]];
                    if (v.length) { cached = v; return; }
                }
                if (line.length == 0) inPkg = NO;    // 空行 = deb 记录结束
            }
        }
    });
    return cached;
}

// 温度：-999（TG_TEMP_UNKNOWN）和 -1 都是无效哨兵。
// iPhone 上电池/SoC 不会低于 -50°C，用这个界限兜住所有哨兵值。
static NSString *tg_temp_text(id v) {
    if (![v isKindOfClass:[NSNumber class]]) return @"读取失败";
    double t = [v doubleValue];
    if (t < -50.0) return @"读取失败";
    return [NSString stringWithFormat:@"%.1f °C", t];
}

// 亮度：TGSensorScreenBrightness 读不到时返回 -1
static NSString *tg_nits_text(id v) {
    if (![v isKindOfClass:[NSNumber class]]) return @"读取失败";
    double n = [v doubleValue];
    if (n < 0) return @"读取失败";
    return [NSString stringWithFormat:@"%.0f nits", n];
}

// 把走势图压成「一行」：按字体实测宽度逐步减列，直到放得下。
//
// 不能靠估计一屏能放几个方块字符 —— 方块走的是 fallback 字体，
// 不同机型/字号下宽度不一样，猜大了就会折成三四行（实测 63 列折 4 行）。
// 这里直接用 UIAlertController 正文的 13pt 系统字号量宽度，取真正放得下的列数。
#define TG_SPARK_MAXWIDTH 232.0

static NSDictionary *tg_spark_attrs(void) {
    static NSDictionary *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @{ NSFontAttributeName: [UIFont systemFontOfSize:13.0] };
    });
    return a;
}

static NSString *tg_spark_fit(const TGHistRing *ring, char metric) {
    char buf[TG_SPARK_BUF];
    NSString *last = @"";
    for (int cols = TG_SPARK_COLUMNS; cols >= 8; cols -= 2) {
        size_t need = (size_t)cols * 3 + 1;      // 方块梯度每字形 3 字节
        if (need > sizeof(buf)) continue;
        tg_hist_sparkline(ring, 0, metric, TG_SPARK_GRADIENT, 0, 0, buf, need);
        NSString *t = [NSString stringWithUTF8String:buf];
        if (!t.length) continue;
        last = t;
        if ([t sizeWithAttributes:tg_spark_attrs()].width <= TG_SPARK_MAXWIDTH) return t;
    }
    return last;
}

@implementation TGRootListController

// 关键：PSListController 不会自动加载 Root.plist，必须显式实现。
// 少了这个方法，设置里能看到条目，但点进去是空白页（正是这次排障踩到的坑）。
// 面板里显示真实版本，避免 footer 写死后让人误判是否更新
- (void)tg_stampVersionIntoFooter {
    // 以已装包版本为准（dpkg），不再拿面板 bundle 写死的 1.0.0
    NSString *ver = [self tg_short_version];
    for (PSSpecifier *sp in _specifiers) {
        NSString *label = sp.properties[@"label"];
        // 1.0.50 起没有「总开关」（批量开关已删），挂到第一组的分组标题上
        if ([label hasPrefix:@"①"]) {
            [sp setProperty:[NSString stringWithFormat:@"ThermalGuard %@", ver]
                     forKey:@"label"];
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
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *k = specifier.properties[@"key"];
    if (k.length) {
        CFPreferencesSetAppValue((__bridge CFStringRef)k,
                                 (__bridge CFPropertyListRef)value,
                                 CFSTR("com.noct.thermalguard"));
        CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard"));
    }
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.noct.thermalguard/settingsChanged"), NULL, NULL, YES);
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

// 版本号：已装包版本为准，再注明「运行中」的是哪个 —— 升级后插件没重载时
// 这两个值会不同，分开写才不会让人误判升级是否生效。
- (NSString *)tg_version_string {
    NSString *installed = tg_installed_package_version();
    NSDictionary *st = tg_status_dict();
    NSString *running = st[@"version"];

    // 插件停写时，"运行中" 没有任何意义 —— 那个值是崩溃前的旧快照。
    // 显示成「已装 1.0.62（插件未运行）」比「运行中 1.0.60」诚实得多：
    // 后者会让人以为装的是老版本、升级没成功。
    BOOL stale = st ? tg_status_stale(st) : YES;
    if (stale) {
        if (installed.length) return [NSString stringWithFormat:@"%@（插件未运行）", installed];
        if (running.length)   return [NSString stringWithFormat:@"%@（插件未运行）", running];
        return @"未知";
    }

    if (installed.length && running.length && ![installed isEqualToString:running])
        return [NSString stringWithFormat:@"%@（运行中 %@）", installed, running];
    if (installed.length) return installed;
    if (running.length)   return running;
    return @"?";
}

// 分组标题用的短版本（只放一个数，不带上「运行中」）
- (NSString *)tg_short_version {
    NSString *installed = tg_installed_package_version();
    if (installed.length) return installed;
    NSString *running = tg_status_dict()[@"version"];
    if (running.length) return running;
    NSString *b = [[NSBundle bundleForClass:[self class]]
                      infoDictionary][@"CFBundleShortVersionString"];
    return b.length ? b : @"?";
}

- (void)showStatus:(id)sender {
    NSDictionary *st = tg_status_dict();

    // —— 面板自己读硬件 ——
    // thermalmonitord 是沙盒进程，写文件会被拦；面板在 Settings 进程里有 no-sandbox，
    // 所以面板直读比等状态文件更实时。
    //
    // 以前「面板直读」和「插件状态」各列一份，导致 SoC 结温 / 电池温度 / 充电状态
    // 各出现两遍，而且两个数值还不一定相同（一个是现读，一个是几秒前的快照）。
    // 现在每个指标只出现一次：面板直读优先，读不到才退回状态文件。
    int64_t batTempRaw = 0, amperage = 0, voltage = 0, extConn = 0, isCharging = 0;
    BOOL hasBatTemp = tg_battery_prop(CFSTR("Temperature"), &batTempRaw);
    BOOL hasAmp     = tg_battery_prop(CFSTR("InstantAmperage"), &amperage);
    BOOL hasVolt    = tg_battery_prop(CFSTR("Voltage"), &voltage);
    BOOL hasExt     = tg_battery_prop(CFSTR("ExternalConnected"), &extConn);
    BOOL hasChg     = tg_battery_prop(CFSTR("IsCharging"), &isCharging);
    double dieC     = tg_die_temp_direct();

    NSString *ver = [self tg_version_string];

    NSString *dieText = dieC > 0
        ? [NSString stringWithFormat:@"%.1f °C", dieC]
        : (st ? tg_temp_text(st[@"dieC"]) : @"读取失败");
    NSString *batText = hasBatTemp
        ? [NSString stringWithFormat:@"%.1f °C", batTempRaw / 100.0]
        : (st ? tg_temp_text(st[@"batteryC"]) : @"读取失败");

    NSString *chgText;
    if (hasExt && hasChg) {
        chgText = [NSString stringWithFormat:@"%@ · %@",
                   extConn ? @"充电器已连接" : @"未接充电器",
                   isCharging ? @"正在充电" : @"未在充电"];
    } else if (st) {
        chgText = [st[@"charging"] boolValue] ? @"正在充电" : @"未在充电";
    } else {
        chgText = @"读取失败";
    }

    NSMutableString *msg = [NSMutableString string];
    if (st) [msg appendString:tg_status_age_banner(st)];

    [msg appendFormat:@"版本：%@\n", ver];
    if (st) [msg appendFormat:@"状态更新：%@\n", tg_status_age_text(st)];
    [msg appendString:@"\n"];

    [msg appendFormat:@"机型：%@\n", st ? TGS(st, @"model", @"?") : @"—"];
    [msg appendFormat:@"SoC 结温：%@\n", dieText];
    [msg appendFormat:@"电池温度：%@\n", batText];
    [msg appendFormat:@"充电：%@\n", chgText];
    if (hasAmp && hasVolt) {
        double watts = fabs((double)amperage) * (double)voltage / 1e6;
        [msg appendFormat:@"输入功率：%.1f W（%.0f mA × %.2f V）\n",
            watts, fabs((double)amperage), (double)voltage / 1000.0];
    }
    [msg appendString:@"\n"];

    if (st) {
        [msg appendFormat:@"屏幕亮度：%@\n\n", tg_nits_text(st[@"screenBrightness"])];

        BOOL stale   = tg_status_stale(st);
        BOOL tripped = [st[@"guardTripped"] boolValue];
        // 状态里的 valveEnabled 是插件实际在用的值；旧版插件没这个字段时退回配置。
        BOOL valveEnabled = st[@"valveEnabled"] ? [st[@"valveEnabled"] boolValue]
                                                : tg_pref_bool(@"keepSafeValve", YES);
        BOOL guardEnabled = st[@"guardEnabled"] ? [st[@"guardEnabled"] boolValue]
                                                : tg_pref_bool(@"keepGuard", YES);
        // 停写时不能再说「接管中」——插件没运行，没有任何一层在接管。
        // 安全阀被用户关掉后 valveOpen 恒为 NO，以前一律显示 CLOSED（接管中），
        // 看着像「关了却没生效」。现在明确区分「已停用」和「启用但未触发」。
        NSString *valveText;
        if (stale) {
            valveText = @"—（插件未运行，状态未知）";
        } else if (!valveEnabled) {
            valveText = @"已关闭（未启用，不触发）";
        } else if ([st[@"valveOpen"] boolValue]) {
            valveText = @"OPEN（已交还系统）";
        } else {
            valveText = @"CLOSED（接管中）";
        }
        NSString *guardText;
        if (stale) {
            guardText = @"—（插件未运行，状态未知）";
        } else if (!guardEnabled) {
            guardText = @"已关闭（未启用）";
        } else if (tripped) {
            guardText = [NSString stringWithFormat:@"TRIPPED — %@",
                         TGS(st, @"guardReason", @"?")];
        } else {
            guardText = @"正常（接管中）";
        }
        [msg appendFormat:@"安全阀：%@\n", valveText];
        [msg appendFormat:@"保护开关：%@\n", guardText];
    } else {
        [msg appendString:
            @"还没有插件状态数据。\n"
            @"若重启后仍然如此，说明守护进程没在写状态 —— 把这段发出来即可定位。\n"];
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
        NSString *banner = tg_status_age_banner(st);
        BOOL stale = tg_status_stale(st);
        BOOL tripped = [st[@"guardTripped"] boolValue];
        BOOL guardEnabled = st[@"guardEnabled"] ? [st[@"guardEnabled"] boolValue]
                                                : tg_pref_bool(@"keepGuard", YES);
        NSInteger fails = [st[@"guardFails"] integerValue];
        NSInteger misses = [st[@"guardMisses"] integerValue];
        NSInteger trips = [st[@"guardTripCount"] integerValue];
        msg = [NSString stringWithFormat:
            @"%@状态：%@\n"
            @"原因：%@\n"
            @"累计跳闸：%ld 次\n\n"
            @"连续写失败：%ld 次\n"
            @"连续读温失败：%ld 次\n\n"
            @"%@",
            banner,
            stale ? @"未知（插件未运行，状态未更新）"
                  : (!guardEnabled ? @"已关闭（未启用）"
                  : (tripped ? @"已跳闸（交还系统）" : @"正常（接管中）")),
            TGS(st, @"guardReason", @"?"),
            (long)trips, (long)fails, (long)misses,
            stale ? @"插件当前没有运行，以上是停写前的旧数据。「清除跳闸」只在插件运行时有效。"
                  : (!guardEnabled ? @"保护开关未启用，打开后才会锁存跳闸。"
                  : (tripped ? @"温度类原因会在冷却后自动恢复；写入失败与手动关闭需要点「清除跳闸」。" : @""))];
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
    CFArrayRef raw = CFPreferencesCopyValue(TG_HISTORY_KEY, TG_HISTORY_DOMAIN,
                                            kCFPreferencesCurrentUser,
                                            kCFPreferencesCurrentHost);
    if (!raw) return;
    if (CFGetTypeID(raw) != CFArrayGetTypeID()) { CFRelease(raw); return; }
    NSArray *arr = (__bridge_transfer NSArray *)raw;
    for (id item in arr) {
        if (![item isKindOfClass:[NSString class]]) continue;
        TGHistSample s = {0};
        if (!tg_hist_parse_line([(NSString *)item UTF8String], &s)) continue;
        tg_hist_push(r, &s);
    }
}

// 把状态里的 history 数组（"ts|bat|die|allowed|chg|valve|guard"）渲染成文本报告
- (NSString *)tg_reportFromSamples:(NSArray *)samples {
    NSMutableArray<NSNumber *> *bats = [NSMutableArray array];
    double batMin = 999, batMax = -999, dieMin = 999, dieMax = -999;
    long long tFirst = 0, tLast = 0;
    NSInteger chargingCnt = 0, valveCnt = 0;
    double nitsMin = 1e9, nitsMax = -1e9;
    NSInteger nitsCnt = 0;

    for (NSString *line in samples) {
        if (![line isKindOfClass:[NSString class]]) continue;
        NSArray *f = [line componentsSeparatedByString:@"|"];
        if (f.count < 7) continue;
        long long ts = [f[0] longLongValue];
        double bat = [f[1] doubleValue], die = [f[2] doubleValue];
        // 第 8 列（1.0.50 起）是屏幕亮度；老数据没有这一列时跳过
        if (f.count >= 8) {
            double nits = [f[7] doubleValue];
            if (nits > 0) {
                nitsCnt++;
                if (nits < nitsMin) nitsMin = nits;
                if (nits > nitsMax) nitsMax = nits;
            }
        }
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
        @"安全阀触发：%ld 个\n"
        @"屏幕亮度：%@\n\n"
        @"电池温度走势（左旧右新）\n%@",
        (unsigned long)samples.count, span / 60, span % 60,
        batMin > 900 ? 0 : batMin, batMax < -900 ? 0 : batMax,
        dieMin > 900 ? 0 : dieMin, dieMax < -900 ? 0 : dieMax,
        (long)chargingCnt, (long)valveCnt,
        nitsCnt > 0 ? [NSString stringWithFormat:@"%.0f – %.0f nits（%ld 个样本）",
                       nitsMin, nitsMax, (long)nitsCnt] : @"无记录",
        spark];
}

- (NSString *)tg_sparkline:(NSArray<NSNumber *> *)values {
    if (values.count == 0) return @"（无温度数据）";
    // 方块梯度：8 级，肉眼能看出起伏。以前是 ASCII " .:-=+*#%@"，
    // 在手机上看着就是一串标点，被当成乱码。
    static NSArray<NSString *> *levels = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        levels = @[@"▁", @"▂", @"▃", @"▄", @"▅", @"▆", @"▇", @"█"];
    });
    int n = (int)levels.count;
    double lo = 999, hi = -999;
    for (NSNumber *v in values) { double d = v.doubleValue; if (d < lo) lo = d; if (d > hi) hi = d; }
    if (hi - lo < 0.5) { hi = lo + 1.0; }

    // 同样按实测宽度决定步长，保证只占一行
    NSString *best = @"";
    NSUInteger step = 1;
    while (step <= values.count) {
        NSMutableString *out = [NSMutableString string];
        for (NSUInteger i = 0; i < values.count; i += step) {
            double d = values[i].doubleValue;
            int idx = (int)((d - lo) / (hi - lo) * (n - 1));
            if (idx < 0) idx = 0;
            if (idx >= n) idx = n - 1;
            [out appendString:levels[idx]];
        }
        best = out;
        if ([out sizeWithAttributes:tg_spark_attrs()].width <= TG_SPARK_MAXWIDTH) break;
        step = step + (step / 2) + 1;      // 1→2→4→7→11… 尽快收敛
    }
    return best;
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
        msg = @"还没有记录。\n\n记录由 thermalmonitord 侧按「采样间隔」写入。\n如果一直是空的，说明「启用记录」没开，或插件未加载。";
    } else {
        TGHistStats st;
        tg_hist_stats(&ring, &st);
        char span[32];
        tg_hist_span_text(tg_hist_span_seconds(&ring), span, sizeof(span));

        // 走势图按实测宽度自适应列数，保证一行显示（见 tg_spark_fit）
        NSString *sparkBatStr  = tg_spark_fit(&ring, 'b');
        NSString *sparkNitsStr = tg_spark_fit(&ring, 'n');

        // 注意：不能用 %s 输出走势图。%s 在 NSString 里按 MacRoman
        // （CFStringGetSystemEncoding）解释，方块字符是 UTF-8（▁ = e2 96 81），
        // 会被解成 "‚ñÅ" 那种乱码。这里已是 NSString，用 %@。
        NSString *spanStr      = [NSString stringWithUTF8String:span] ?: @"";

        NSString *nitsLine = st.nitsCount > 0
            ? [NSString stringWithFormat:@"屏幕亮度\n%@\n低 %.0f / 均 %.0f / 高 %.0f nits\n\n",
                 sparkNitsStr, st.minNits, st.avgNits, st.maxNits]
            : @"";

        msg = [NSString stringWithFormat:
            @"样本 %d 条，跨度 %@\n\n"
            @"电池温度\n%@\n低 %.1f / 均 %.1f / 高 %.1f °C\n\n"
            @"%@"
            @"充电样本 %d\n"
            @"安全阀 %d / 保护跳闸 %d",
            n, spanStr,
            sparkBatStr, st.minBatC, st.avgBatC, st.maxBatC,
            nitsLine,
            st.chargeSamples,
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
        // 面板是 mobile 进程，这个域就是它自己的，可以直接清
        CFPreferencesSetValue(TG_HISTORY_KEY, NULL, TG_HISTORY_DOMAIN,
                              kCFPreferencesCurrentUser, kCFPreferencesCurrentHost);
        CFPreferencesSynchronize(TG_HISTORY_DOMAIN, kCFPreferencesCurrentUser,
                                 kCFPreferencesCurrentHost);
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
- (NSArray<NSNumber *> *)choices { return @[@60, @65, @70, @75]; }   // 只要这四档
- (NSString *)titleForValue:(NSInteger)v {
    return [NSString stringWithFormat:@"%ld °C", (long)v];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"安全阀温度";
}
@end

@interface TGGuardSocController : TGNumberListController
@end
@implementation TGGuardSocController
- (NSString *)prefKey { return @"guardSocCelsius"; }
// 上限：72 为默认；若安全阀启用且阈值更高，插件会把过低的值自动抬到「安全阀+3」。
- (NSArray<NSNumber *> *)choices { return @[@72, @75, @78, @80, @82, @85]; }
- (NSString *)titleForValue:(NSInteger)v {
    return [NSString stringWithFormat:@"%ld °C", (long)v];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"保护开关 SoC 上限";
}
@end

@interface TGGuardBatteryController : TGNumberListController
@end
@implementation TGGuardBatteryController
- (NSString *)prefKey { return @"guardBatteryCelsius"; }
- (NSArray<NSNumber *> *)choices { return @[@45, @48, @50, @52, @55]; }
- (NSString *)titleForValue:(NSInteger)v {
    return [NSString stringWithFormat:@"%ld °C", (long)v];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"保护开关电池上限";
}
@end

@interface TGIntervalController : TGNumberListController
@end
@implementation TGIntervalController
- (NSString *)prefKey { return @"historyInterval"; }
- (NSArray<NSNumber *> *)choices { return @[@10, @15, @30, @60, @120]; }
- (NSString *)titleForValue:(NSInteger)v {
    // 跨度 = 容量 × 间隔。容量固定 TG_HIST_CAPACITY（2880 条），不随间隔变。
    // 旧算法 (24*3600/v/60) 除以间隔，间隔越大显示越短，方向是反的。
    NSInteger hours = v > 0
        ? (NSInteger)((double)TG_HIST_CAPACITY * (double)v / 3600.0)
        : 0;
    return [NSString stringWithFormat:@"%ld 秒（约 %ld 小时记录）", (long)v, (long)hours];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"采样间隔";
}
@end
