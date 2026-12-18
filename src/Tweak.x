//
//  Tweak.x —— ThermalGuard 主体（只注入 thermalmonitord）
//
//  三个功能：
//    ① 防降频      : 拦截温控决策树 + 把 CPU 上限钉住，系统不因发热降频
//    ② 防暗屏      : 拦截降亮度决策 + 拉平背光衰减数组
//    ③ 安全阀      : SoC 结温超限 / 读温失败 / 数据过期 → 全部交还系统
//
//  充电功率曲线已移除（1.0.51）：
//    iOS 16.5 的充电 IC 不接受用户态写入，执行层永远退到 L4，
//    任何档位都不会改变实际充电电流。跨机型做这个需要内核补丁，
//    用户态做不到 —— 与其留一个永远显示"未生效"的功能，不如删掉。
//
#define TG_VERSION @"1.0.70"   // 与 control 的 Version 保持一致

// 崩溃循环判定后的冷却重试间隔（秒）。
// 旧实现是判定后直接 return，进程活多久就空转多久 —— 2026-12-08 因此空了 12.8 小时。
// 装 hook 会崩，所以不能马上重试；但也不能永不再试，600 秒后重来一次。
#define TG_RETRY_AFTER_SEC 600

#import <substrate.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <sys/time.h>
#import <sys/stat.h>   // chmod() 在这里，unistd.h 只声明 chown()
#import <unistd.h>

#import "TGLog.h"
#import "TGCompat.h"
#import "TGConfig.h"
#import "TGSensor.h"
#import "TGSafety.h"
#import "TGHistory.h"
#import "TGSafeBoot.h"
#import "TGProtect.h"


// 热状态 / 热通知 / 防暗屏的计数统一由 TGProtect.m 提供（TGProtectStats()）。
#import "TGHooks.h"

#pragma mark - 全局状态

// 私有类前置声明：Logos 的 %hook 需要类名在编译期可见（否则只发警告，
// 但显式声明可以让类型检查真正生效）
@class CommonProduct;

static volatile BOOL     g_valveOpen = NO;

static volatile BOOL     g_charging  = NO;   // 系统认为正在充电（状态展示用）
static volatile BOOL     g_pluggedIn = NO;   // 插着电源（状态展示用）
static dispatch_source_t g_timer     = NULL;

static NSString *const kStatusPath =
    @"/var/mobile/Library/Preferences/com.noct.thermalguard.status.plist";

// roothide 下 /var/mobile/Library/Preferences 仍然是用户数据目录（不在 jbroot 里），
// 写这里不需要 libroot 映射。但状态文件必须由 mobile 可读 —— 设置面板是 mobile 身份。
static void tg_fix_status_ownership(NSString *path) {
    // thermalmonitord 以 root 跑，写出来默认 root:wheel 0600，
    // 设置面板（mobile）会读不到 → 表现为"一直显示读取失败"。
    chown(path.fileSystemRepresentation, 501, 501);   // mobile:mobile
    chmod(path.fileSystemRepresentation, 0644);
}

static double tg_now(void) {
    struct timeval tv; gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

// 状态文件写入（定义在下方；这里先声明，因为 tg_refresh_state 要用）
static void tg_write_status(BOOL force);

#pragma mark - 频率上限决策

// 返回当前允许的 CPU 上限（MHz）；-1 = 不干预
static NSMutableArray<NSString *> *tg_events(void); // 前向声明
static void tg_log_event(NSString *fmt, ...);       // 前向声明
static NSMutableArray<NSString *> *tg_recent_samples(void);
static void tg_recent_push(double bat, double die, NSInteger allowed,
                           BOOL charging, BOOL valve, uint32_t guard);

static NSInteger tg_allowed_mhz(void) {
    TGConfig *c = TGConfig.shared;
    // 不再看「总开关」：每个功能开关自己说了算（见 TGConfig.m 的说明）
    if (g_valveOpen) return -1;

    if (![c throttleActive]) return -1;
    return c.hardwareMaxMHz;
}

#pragma mark - 状态刷新

static void tg_refresh_state(void) {
    g_charging = TGSensorIsCharging();
    g_pluggedIn = TGSensorIsPluggedIn();

    // 只跑一次：主动触发被 hook 的入口，确认拦截层真的装上了
    {
        static BOOL did = NO;
        if (!did) { did = YES; TGProtectHookSelfTest(); }
    }

    // ① 安全阀（瞬时）
    BOOL now = TGSafeValveOpen();
    if (now != g_valveOpen) {
        g_valveOpen = now;
        if (now) {
            // 交还系统（防降频/防暗屏由 TGProtect 的判定点统一放行）
        }
        TGInfo(@"安全阀 %@ (die=%.1f°C battery=%.1f°C charging=%d)",
               now ? @"OPEN — 交还系统" : @"CLOSED — 接管中",
               TGSensorDieTemperature(), TGSensorBatteryTemperature(), g_charging);
    }

    // ② 保护开关（锁存）
    double soc = TGSensorDieTemperature();
    double bat = TGSensorBatteryTemperature();
    BOOL socValid = (soc != TG_TEMP_UNKNOWN);
    BOOL wasTripped = (TGSafety.shared.reasons != TGGuardNone);
    BOOL tripped = [TGSafety.shared tickWithSocC:soc
                                        batteryC:(bat == TG_TEMP_UNKNOWN ? 0.0 : bat)
                                        socValid:socValid];
    if (tripped && !wasTripped) {
        // 刚跳闸：立刻落盘，让面板看到新状态
        tg_write_status(YES);
    }
}

#pragma mark - 状态文件

static void tg_write_status_impl(void);   // 前向声明

// 清掉 ≤1.0.50 遗留的键。1.0.51 删掉了充电功率曲线，但旧版本写进
// 状态文件和偏好 plist 的键不会自己消失 —— 面板/诊断看到它们会误判。
// 只在 ctor 跑一次，写 NULL 即删除该键。
static void tg_purge_legacy_keys(void) {
    // 偏好域：≤1.0.50 的充电曲线键。1.0.51 的代码不再读它们，
    // 但 plist 里留着会让旧面板/诊断误判。写 NULL 即删除。
    static const char *kPrefKeys[] = {
        "enabled", "simLevel", "mode",
        "chargeCurve", "chargeMode", "chargeModeEnabled",
        "chargeStartCelsius", "chargeStopCelsius",
        "chargeFullWatt", "chargeFloorWatt", "chargeDeadbandWatt",
        "chargeSlewDownWps", "chargeSlewUpWps", "chargeEmaAlpha", "chargeCapWatt",
        "hardwareMaxChargeWatt",
    };
    for (size_t i = 0; i < sizeof(kPrefKeys)/sizeof(kPrefKeys[0]); i++) {
        CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, kPrefKeys[i],
                                                  kCFStringEncodingUTF8);
        if (!k) continue;
        CFPreferencesSetValue(k, NULL, CFSTR("com.noct.thermalguard"),
                              CFSTR("mobile"), kCFPreferencesCurrentHost);
        CFRelease(k);
    }
    CFPreferencesSynchronize(CFSTR("com.noct.thermalguard"),
                             CFSTR("mobile"), kCFPreferencesCurrentHost);
TGInfo(@"已清理旧版本遗留键");
}


// thermalmonitord 是低频进程，但状态文件里有 IOKit 读（电流/瓦数）。
// 500ms 写一次会造成每秒 2 次 IOKit 往返 —— 对节电和稳定性都没好处。
// 这里节流到 2 秒；重要状态变化（跳闸/安全阀）用 force 立即落盘。
static void tg_write_status(BOOL force) {
    static double lastWrite = 0;
    double now = tg_now();
    if (!force && lastWrite > 0 && (now - lastWrite) < 2.0) return;
    lastWrite = now;
    tg_write_status_impl();
}

static void tg_write_status_impl(void) {
    TGConfig *c = TGConfig.shared;
    NSInteger allow = tg_allowed_mhz();

    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSNumber *> *ps = TGProtectStats();
    d[@"version"]       = TG_VERSION;
    {
        static double peak = -1;
        static double peakAt = 0;
        double b = TGSensorScreenBrightness();
        double now3 = tg_now();
        if (b > peak || (now3 - peakAt) > 60.0) { peak = b; peakAt = now3; }
        d[@"screenBrightness"] = @(b);
        d[@"screenBrightnessPeak"] = @(peak);      // 最近 60 秒峰值
        d[@"thermalStateRaw"]     = ps[@"thermalStateRaw"];
        d[@"thermalStateApplied"] = ps[@"thermalStateApplied"];
        d[@"notifSeen"]    = ps[@"notifSeen"];
        d[@"notifApplied"] = ps[@"notifApplied"];
        d[@"notifBlocks"]  = ps[@"notifBlocks"];
        d[@"tempC"]        = ps[@"tempC"];
        d[@"hookCount"]    = ps[@"hookCount"];
    // 钩子自检：1=钩子活着 0=没挂上 -1=未跑
    d[@"hookSelfTestIOKit"] = ps[@"hookSelfTestIOKit"];
    d[@"hookSelfTestObjC"]  = ps[@"hookSelfTestObjC"];
    d[@"hookSelfTestOrig"]  = ps[@"hookSelfTestOrig"];
    d[@"configHook"]        = ps[@"configHook"];
    d[@"configDlopen"]      = ps[@"configDlopen"];
    d[@"configDlsym"]       = ps[@"configDlsym"];
    d[@"configErr"]         = ps[@"configErr"];
    d[@"configPatchCalls"]  = ps[@"configPatchCalls"];
    d[@"configPatchValues"] = ps[@"configPatchValues"];
    }
    d[@"model"]         = c.modelName ?: @"?";
    d[@"hardwareMaxMHz"] = @(c.hardwareMaxMHz);
    // 原样写：-1 = 不干预（阀门开 / 防降频关）。
    // 以前写 @(allow > 0 ? allow : 0) 会把 -1 压成 0，
    // 面板显示「CPU 上限：0 MHz」，而且和 history 里存的 -1 对不上。
    d[@"allowedMHz"]    = @(allow);
    d[@"throttleBlocks"] = ps[@"throttleBlocks"];   // 累计防降频拦截数
    d[@"charging"]      = @(g_charging);
    d[@"pluggedIn"]     = @(g_pluggedIn);
    d[@"throttleActive"] = @([c throttleActive]);
    d[@"antiDim"]       = @([c dimActive]);
    d[@"anyFeature"]    = @([c anyFeatureActive]);   // 三个功能任一开着
    d[@"valveOpen"]     = @(g_valveOpen);
    // 阀门是否启用（keepSafeValve）。只看 valveOpen 分不清「启用了但温度没到」
    // 和「用户把安全阀关了」，面板必须能区分这两种 CLOSED。
    d[@"valveEnabled"]  = @(c.safeValve);

    double die = TGSensorDieTemperature();
    double bat = TGSensorBatteryTemperature();
    // 读不到也必须写。以前是「!= UNKNOWN 才写」，失效时旧值留在盘上，
    // 面板拿到的永远是上一次的好值，「读取失败」那支永远走不到。
    d[@"dieC"]     = @(die == TG_TEMP_UNKNOWN ? TG_TEMP_UNKNOWN : die);
    d[@"batteryC"] = @(bat == TG_TEMP_UNKNOWN ? TG_TEMP_UNKNOWN : bat);

    // 温控记录：主循环每 500ms 调一次，内部自己按 historyInterval 节流
    [[TGHistory shared] recordBatteryC:(bat == TG_TEMP_UNKNOWN ? -1.0 : bat)
                                  dieC:(die == TG_TEMP_UNKNOWN ? -1.0 : die)
                                  nits:(TGSensorScreenBrightness())
                                allowed:(allow)
                              charging:g_charging
                                 valve:g_valveOpen
                             guardMask:[TGSafety.shared reasons]
                             tempValid:(bat != TG_TEMP_UNKNOWN)];

    NSDictionary *gdiag = [TGSafety.shared diagnostics];
    for (NSString *k in gdiag) d[k] = gdiag[k];
    d[@"guardEnabled"] = @(c.guardEnabled);

    // 持久环的样本数 —— 和上面 d[@"history"] 那个内存里的最近列表不是一回事
    d[@"historySampleCount"] = @([[TGHistory shared] sampleCount]);
    d[@"dimBlockCount"] = ps[@"dimBlocks"];      // 防降亮度生效次数
    d[@"bkWriteSeen"]   = ps[@"iokitSeen"];      // IOKit 属性写入调用次数
    d[@"bkWriteBlock"]  = ps[@"iokitBlocked"];   // 被拦下的次数（>0 才算防暗屏真的在干活）
    d[@"connectBlocked"] = ps[@"connectBlocked"];// IOConnectCallMethod 拦截次数

    // 每 30 秒存一个样本（和 historyInterval 默认值一致）
    // 只在新增样本时把整个数组附进状态，避免每 2 秒重复写十几 KB。
    {
        static double lastSample = 0;
        static BOOL needAttach = YES;
        double now2 = tg_now();
        if (lastSample == 0 || (now2 - lastSample) >= 30.0) {
            lastSample = now2;
            tg_recent_push(bat == TG_TEMP_UNKNOWN ? -1 : bat,
                           die == TG_TEMP_UNKNOWN ? -1 : die,
                           allow, g_charging, g_valveOpen,
                           (uint32_t)TGSafety.shared.reasons);
            needAttach = YES;
        }
        if (needAttach) {
            needAttach = NO;
            @synchronized (tg_recent_samples()) {
                NSArray *snap = [tg_recent_samples() copy];
                if (snap.count) d[@"history"] = snap;
            }
        }
    }
    @synchronized (tg_events()) {
        NSArray *snap = [tg_events() copy];
        if (snap.count) d[@"events"] = snap;
    }
    d[@"updated"] = @((long long)([[NSDate date] timeIntervalSince1970] * 1000));

    // 面板侧已改为直读 IOKit/IOHID，不再依赖这个文件；
    // 这里保留写盘+CFPreferences 双通道，方便将来排查。
    // 主干通路：把状态写进 mobile 偏好域。
    // thermalmonitord 的沙盒禁止直接写 /var/mobile，但 CFPreferencesSetValue
    // 指定 userName="mobile" 时由 cfprefsd 代写，实测成功，且文件属主是
    // mobile:mobile —— 设置面板（同为 mobile）可直接读。
    {
        CFStringRef mdom = CFSTR("com.noct.thermalguard.status");
        for (NSString *k in d) {
            id v = d[k];
            if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]] ||
                [v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]]) {
                CFPreferencesSetValue((__bridge CFStringRef)k,
                                      (__bridge CFPropertyListRef)v,
                                      mdom, CFSTR("mobile"), kCFPreferencesCurrentHost);
            }
        }
        // 只清明确列出的旧版本遗留键。
        //
        // 原实现是「域里所有不在本次 d 里的键全删」，这会误伤同一域的其它写入方：
        // sb/Tweak.x 往 com.noct.thermalguard.status 写 sbBlockPaste，
        // 每次 thermalmonitord 启动都会被这里删掉（设备上实测该键数量恒为 0）。
        // 改成白名单之后，只删 ↓ 这个表里的历史键，别人写的键不再受影响。
        {
            static BOOL purged = NO;
            if (!purged) {
                purged = YES;
                static const char *kLegacyStatusKeys[] = {
                    // 面板早期排障写进去的探针
                    "sb_diag",
                    // ≤1.0.50 的充电功率曲线
                    "chargeCurve", "chargeMode", "chargeModeEnabled",
                    "chargeStartCelsius", "chargeStopCelsius",
                    "chargeFullWatt", "chargeFloorWatt", "chargeDeadbandWatt",
                    "chargeSlewDownWps", "chargeSlewUpWps", "chargeEmaAlpha",
                    "chargeCapWatt", "hardwareMaxChargeWatt",
                    // ≤1.0.50 的总开关 / 模拟档位
                    "simLevel", "mode", "enabled",
                    // 本版改名的旧键，留着会让面板读到过时值
                    "thermalStateBlocked", "historyCount",
                    // 1.0.57 删掉全类枚举钩子后不再有这三个
                    "supervisorHooks", "supervisorClass", "supervisorHits",
                };
                for (size_t i = 0; i < sizeof(kLegacyStatusKeys)/sizeof(kLegacyStatusKeys[0]); i++) {
                    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault,
                                                              kLegacyStatusKeys[i],
                                                              kCFStringEncodingUTF8);
                    if (!k) continue;
                    CFPreferencesSetValue(k, NULL, mdom, CFSTR("mobile"),
                                          kCFPreferencesCurrentHost);
                    CFRelease(k);
                    TGInfo(@"清理旧状态键 %s", kLegacyStatusKeys[i]);
                }
            }
        }
        CFPreferencesSynchronize(mdom, CFSTR("mobile"), kCFPreferencesCurrentHost);
    }

    if (![d writeToFile:kStatusPath atomically:YES]) {
        // 沙盒进程写不了 /var/mobile（预期），降级到 CFPreferences。
        //
        // 注意必须显式指定 userName="mobile"：CFPreferencesSetAppValue 等价于
        // 当前用户（thermalmonitord 是 root），写进 root 域面板根本读不到 ——
        // 那样兜底就白兜了。
        CFStringRef dom = CFSTR("com.noct.thermalguard.status");
        for (NSString *k in d) {
            id v = d[k];
            if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]] ||
                [v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]]) {
                CFPreferencesSetValue((__bridge CFStringRef)k,
                                      (__bridge CFPropertyListRef)v,
                                      dom, CFSTR("mobile"), kCFPreferencesCurrentHost);
            }
        }
        CFPreferencesSynchronize(dom, CFSTR("mobile"), kCFPreferencesCurrentHost);
        // 面板是 mobile 进程，要读 /var/root 下的状态必须放宽权限：
        // 目录 0711（可穿越、不可列目录）+ 文件 0644。
        // 权限必须整条链放开：mobile 无法穿越 /var/root（默认 0700），
        // 只改 Preferences 目录没用。0711 = 可穿越、不可列目录，
        // 目录内其他文件仍是 0600，只有状态文件 0644 可读。
        static dispatch_once_t oncePerm;
        dispatch_once(&oncePerm, ^{
            chmod("/var/root", 0711);
            chmod("/var/root/Library", 0711);
            chmod("/var/root/Library/Preferences", 0711);
        });
        chmod("/var/root/Library/Preferences/com.noct.thermalguard.status.plist", 0644);
    } else {
        tg_fix_status_ownership(kStatusPath);
    }
}

#pragma mark - ① 防降频

%hook CommonProduct

- (id)initProduct:(id)params {
    id r = %orig;
    TGSensorAttachCommonProduct((TGCommonProduct *)self);
    TGInfo(@"CommonProduct 附着：%@ max=%ldMHz",
           TGConfig.shared.modelName,
           (long)TGConfig.shared.hardwareMaxMHz);
    return r;
}

// 温度 getter 保留：保护开关的数据源
- (int)gasGaugeBatteryTemperature {
    int raw = %orig;
    if (raw > 0 && raw < 15000) TGSensorRecordBatteryCelsius(raw / 100.0);
    return raw;
}

// 注意：决策树、热状态、热模拟模式、热压力通知、MitigationController 全部搬到
// src/TGProtect.m。同一方法不要在这里再挂一遍，
// 否则两个替换实现会互相套娃。

%end

#pragma mark - ① 防降频 / 热通知：执行层已迁移

// 旧实现（NotificationManager / MitigationController 的 12 个 %hook）已删除，
// 由 TGProtect.m 的执行层接管：
//   · ThermalManager evaluateDecisionTree / updateThermalNotification:
//   · NotificationManager updateThermalNotification:
//   · MitigationController setMaxCPUPowerTarget / setCPULowPowerTarget /
//     setCPUPowerZoneTarget / setPackageLowPowerTarget /
//     updateCPU|GPU|Package / setCPMSMitigationsEnabled
//     （setCPUPowerCeiling|Floor 两个空转发钩子已在 1.0.61 移除，
//       签名与实际 ABI 不符导致 thermalmonitord SIGSEGV）
//   · ApplePPMCPU setCPULevel: / updateCPU
// 判定统一走 TGProtectAllowsSystem()（70°C 安全阀）。

#pragma mark - ② 防降亮度：执行层已迁移

// 旧实现（NSDictionary 热控 plist 拉平 + BrightnessSystemClient 属性拦截）已删除，
// 由 TGProtect.m 的 IOKit 层接管：
//   · IOServiceSetProperty：按属性名过滤 brightness/backlight/displaystatus/sunlight
//   · IOConnectCallMethod ：AppleSPU 连接上的写通路拦截
//   · CommonProduct setThermalState: / putDeviceInThermalSimulationMode: 钉死
// 判定统一走 TGProtectAllowsSystem()。


static void tg_settings_changed(CFNotificationCenterRef c, void *o, CFStringRef n,
                                const void *obj, CFDictionaryRef u) {
    [TGConfig.shared reload];
    tg_refresh_state();
    TGInfo(@"设置已重新加载");
}

// 偏好指纹：用于「不依赖 Darwin 通知」的热生效。
// 实测 thermalmonitord 收不到我们发的设置通知（沙盒或通知中心限制），
// 所以主循环里每 5 秒主动比对一次关键偏好，变了就重载 —— 面板拨开关立即生效。
// 事件日志：沙盒进程写不了文件，但 CFPreferences 的 root 域可以持久化。
// 保留最近 60 条，明天插电脑由 tgdiag.sh 直接读取。
static NSMutableArray<NSString *> *tg_events(void) {
    static NSMutableArray *ev = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ev = [NSMutableArray array]; });
    return ev;
}

static void tg_log_event(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    double die = TGSensorDieTemperature();
    double bat = TGSensorBatteryTemperature();
    NSString *line = [NSString stringWithFormat:@"%ld die=%@ bat=%@ %@",
        (long)[[NSDate date] timeIntervalSince1970],
        die == TG_TEMP_UNKNOWN ? @"?" : [NSString stringWithFormat:@"%.1f", die],
        bat == TG_TEMP_UNKNOWN ? @"?" : [NSString stringWithFormat:@"%.1f", bat],
        msg];

    NSMutableArray *ev = tg_events();
    @synchronized (ev) {
        [ev addObject:line];
        while (ev.count > 60) [ev removeObjectAtIndex:0];
    }
    TGInfo(@"[事件] %@", line);
}

// 近期样本：给设置面板的「温控记录」用。
// dylib 写不了 /var/mobile，所以把样本随状态一起写进 root 域，
// 面板再通过 TG_STATUS_PATH（root 域，权限放宽到可读）取。
static NSMutableArray<NSString *> *tg_recent_samples(void) {
    static NSMutableArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

static void tg_recent_push(double bat, double die, NSInteger allowed,
                           BOOL charging, BOOL valve, uint32_t guard) {
    NSString *line = [NSString stringWithFormat:@"%ld|%.1f|%.1f|%ld|%d|%d|%u|%.0f",
        (long)[[NSDate date] timeIntervalSince1970],
        bat, die, (long)allowed, charging ? 1 : 0, valve ? 1 : 0, guard,
        TGSensorScreenBrightness()];
    NSMutableArray *a = tg_recent_samples();
    @synchronized (a) {
        [a addObject:line];
        while (a.count > 480) [a removeObjectAtIndex:0];   // 4 小时 @30s
    }
}

static uint64_t tg_prefs_fingerprint(void) {
    static CFStringRef keys[] = {
        CFSTR("antiThrottle"), CFSTR("antiDim"),
        CFSTR("keepSafeValve"), CFSTR("safeValveCelsius"), CFSTR("keepGuard"),
        CFSTR("historyEnabled"), CFSTR("historyInterval"),
    };
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < sizeof(keys)/sizeof(keys[0]); i++) {
        CFPropertyListRef v = CFPreferencesCopyValue(keys[i], CFSTR("com.noct.thermalguard"),
                                                     CFSTR("mobile"), kCFPreferencesCurrentHost);
        double num = -1.0;
        if (v) {
            CFTypeID t = CFGetTypeID(v);
            if (t == CFNumberGetTypeID())
                CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &num);
            else if (t == CFBooleanGetTypeID())
                num = CFBooleanGetValue((CFBooleanRef)v) ? 1.0 : 0.0;
            CFRelease(v);
        }
        h = (h ^ (uint64_t)(int64_t)llround(num * 100.0)) * 1099511628211ull;
    }
    return h;
}

static uint64_t g_prefsHash    = 0;
static double   g_prefsChecked = 0;

// 1.0.50：「一键全开 / 全关」批量开关已移除。
// 面板每个开关就是最终状态，dylib 不再替用户批量改写其它键。


static void tg_poll_prefs(void) {
    double now = tg_now();
    if (g_prefsChecked > 0 && (now - g_prefsChecked) < 5.0) return;
    g_prefsChecked = now;

    uint64_t h = tg_prefs_fingerprint();
    if (g_prefsHash == 0) { g_prefsHash = h; return; }
    if (h == g_prefsHash) return;
    g_prefsHash = h;
    tg_log_event(@"设置热重载");
    TGInfo(@"偏好变化，热重载");
    tg_settings_changed(NULL, NULL, NULL, NULL, NULL);
}

// 崩溃循环判定。返回 YES 表示本次应该自我禁用，一个 hook 都不装。
//
// 这个插件注入 thermalmonitord —— iOS 的温控守护进程。%ctor 崩了 launchd 会
// 立刻重拉，然后再次崩，形成崩溃循环，导致整机温控与电池上报全丢。
// 只有一个测试机的人承受不起这个，所以先算命再动手。
// thermalmonitord 是沙盒进程，写 /var/mobile 必然失败（实测 13 个路径全被拒）。
// 崩溃计数必须用 CFPreferences（走 cfprefsd，不受进程沙盒限制），
// 否则每次启动都读到空状态 → bootCount 永远 0 → 保护形同虚设。
static BOOL tg_boot_guard_tripped(void) {
    CFStringRef dom = CFSTR("com.noct.thermalguard.bootcount");

    TGBootState st = {0};
    CFPropertyListRef lastRef = CFPreferencesCopyAppValue(CFSTR("last"), dom);
    CFPropertyListRef cntRef  = CFPreferencesCopyAppValue(CFSTR("count"), dom);
    if (lastRef && CFGetTypeID(lastRef) == CFNumberGetTypeID())
        CFNumberGetValue((CFNumberRef)lastRef, kCFNumberSInt64Type, &st.lastBootAt);
    if (cntRef && CFGetTypeID(cntRef) == CFNumberGetTypeID()) {
        int c = 0;
        CFNumberGetValue((CFNumberRef)cntRef, kCFNumberIntType, &c);
        st.bootCount = c;
    }
    if (lastRef) CFRelease(lastRef);
    if (cntRef) CFRelease(cntRef);

    int64_t now = (int64_t)[[NSDate date] timeIntervalSince1970];
    TGBootResult r = TGBootEvaluate(&st, now, 4, 180);

    CFNumberRef newLast = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &st.lastBootAt);
    int newCount = st.bootCount;
    CFNumberRef newCnt = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &newCount);
    if (newLast) { CFPreferencesSetAppValue(CFSTR("last"), newLast, dom); CFRelease(newLast); }
    if (newCnt)  { CFPreferencesSetAppValue(CFSTR("count"), newCnt, dom); CFRelease(newCnt); }
    CFPreferencesAppSynchronize(dom);

    if (r == TGBootResultTripped) {
        TGErr(@"========== 崩溃循环保护已触发 ==========");
        TGErr(@"3 分钟内已启动 %d 次，本次不安装任何 hook。", st.bootCount);
        TGErr(@"热控与电池上报保持系统原样，手机可正常使用。");
        TGErr(@"%d 秒后会自动重试一次安装（不会永久放弃）。", (int)TG_RETRY_AFTER_SEC);
        TGErr(@"要立刻恢复：defaults delete com.noct.thermalguard.bootcount 后重启 thermalmonitord");
        TGErr(@"=======================================");
        return YES;
    }
    return NO;
}

// 真正的启动序列。
// 抽成函数是为了崩溃循环时的冷却重试能原样复用它，避免复制一遍安装代码。
static void tg_startup(void) {
    static BOOL started = NO;
    if (started) return;      // 重试与正常路径不会同时跑
    started = YES;

    @autoreleasepool {
        tg_purge_legacy_keys();

        // DeviceMonitor 是延迟加载的私有框架：不先 dlopen，%init 会把 hook 装在 nil 类上
        NSString *dm = TGRootfsPath(@"/System/Library/PrivateFrameworks/DeviceMonitor.framework/DeviceMonitor");
        if (!dlopen(dm.UTF8String, RTLD_NOW | RTLD_GLOBAL))
            TGErr(@"dlopen DeviceMonitor 失败: %s", dlerror());

        // 三件套执行层（防降频 / 防降亮度 / 70°C 安全阀）
        TGProtectInstall();

        %init;

        int guardTest = TGGuardSelfTest();
        if (guardTest != 0)
            TGErr(@"保护开关自检失败（用例 %d）—— 保护逻辑有 bug，已强制跳闸", guardTest);
        else
            TGInfo(@"保护开关自检通过");

        TGConfig *c = TGConfig.shared;
        TGInfo(@"就绪：throttle=%d dim=%d 阀=%d@%.0f°C",
               [c throttleActive], [c dimActive],
               c.safeValve, c.safeValveC);

        tg_refresh_state();
        tg_write_status(YES);

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL, tg_settings_changed,
            TG_NOTIFY_RELOAD, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        tg_log_event(@"启动 v%@ antiThrottle=%d antiDim=%d",
                     TG_VERSION,
                     TGConfig.shared.antiThrottle,
                     TGConfig.shared.antiDim);

        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (g_timer) {
            // 500ms：比温度传感器刷新（1s）快一倍，足够跟手又不会写风暴
            dispatch_source_set_timer(g_timer, DISPATCH_TIME_NOW,
                                      500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(g_timer, ^{
                // 稳定运行 60 秒后把崩溃计数清零。
                // 否则反复重装/手动重启也会累计，最后被自己的保护机制禁用。
                {
                    static double firstTick = 0;
                    static BOOL resetDone = NO;
                    if (firstTick == 0) firstTick = tg_now();
                    if (!resetDone && (tg_now() - firstTick) >= 60.0) {
                        resetDone = YES;
                        CFPreferencesSetAppValue(CFSTR("count"),
                            (__bridge CFPropertyListRef)@(0),
                            CFSTR("com.noct.thermalguard.bootcount"));
                        CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard.bootcount"));
                        tg_log_event(@"稳定运行 60 秒，崩溃计数已清零");
                    }
                }
                tg_poll_prefs();       // 每 5 秒比对偏好，替代不可靠的 Darwin 通知
                tg_refresh_state();
                tg_write_status(NO);   // 内部节流到 2 秒，避免 IOKit 读风暴
            });
            dispatch_resume(g_timer);
        }
    }
}

%ctor {
    @autoreleasepool {
        // 第一件事：确认自己不是在一个崩溃循环里
        if (!tg_boot_guard_tripped()) {
            tg_startup();
            return;
        }

        // 已判定崩溃循环：这次不装 hook（装了还会崩），但不永久放弃。
        // 冷却后重试一次 —— 计数窗口早过了 180 秒，届时判定会重新放行。
        TGInfo(@"崩溃循环：%d 秒后重试安装", (int)TG_RETRY_AFTER_SEC);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                          (int64_t)(TG_RETRY_AFTER_SEC * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            tg_startup();
        });
    }
}

