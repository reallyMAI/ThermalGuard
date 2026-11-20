//
//  Tweak.x —— ThermalGuard 主体（只注入 thermalmonitord）
//
//  四个功能：
//    ① 防降频      : 拦截温控决策树 + 把 CPU 上限钉住，系统不因发热降频
//    ② 防暗屏      : 拦截降亮度决策 + 拉平背光衰减数组
//    ③ 充电功率曲线: 电池温度升高 → 线性压低充电功率，15W 地板
//    ④ 安全阀      : SoC 结温超限 / 读温失败 / 数据过期 → 全部交还系统
//
//  为什么充电曲线能成立（见 docs/02-充电功率原理.md）：
//    充电瓦数 = 输入电压 × 输入电流。电流上限是充电 IC 的可写属性，
//    降流后要么充电器切到更低 PDO、要么维持电压少出电，结果都是瓦数下降。
//    真正的困难不是"能不能降"，而是：
//      a) 不同机型暴露的属性不同 → 用四级执行梯子逐级降级（TGCharger）
//      b) 写完要能回读确认 → 写失败立刻回滚，不假装成功
//      c) 温度抖 → EMA + 死区 + 斜率限制（TGCurve）
//
#define TG_VERSION @"1.0.44"   // 与 control 的 Version 保持一致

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
#import "TGCurve.h"
#import "TGSensor.h"
#import "TGCharger.h"
#import "TGSafety.h"
#import "TGHistory.h"
#import "TGSafeBoot.h"

static NSArray *tg_cpufree_probe(void);

// CPU Free 对齐用的 hook 计数（键 = 方法名，值 = 命中次数）
static volatile int   g_stateSeenRaw = -1;   // 系统最后一次要求的热状态
static volatile int   g_stateApplied = -1;   // 实际转交给系统的热状态
static volatile int   g_stateBlocks  = 0;
static volatile unsigned long long g_notifSeen   = 0;  // 系统最后要求的热等级
static volatile unsigned long long g_notifApplied = 0; // 实际广播的热等级
static volatile int   g_notifBlocks = 0;               // 被拦下的次数    // 被我们改写的次数
static NSMutableDictionary *g_cfCounts = nil;
static NSLock *g_cfLock = nil;
static void tg_cf_hit(NSString *name) {
    if (!name) return;
    if (!g_cfLock) g_cfLock = [NSLock new];
    [g_cfLock lock];
    if (!g_cfCounts) g_cfCounts = [NSMutableDictionary dictionary];
    g_cfCounts[name] = @([g_cfCounts[name] integerValue] + 1);
    [g_cfLock unlock];
}
#import "TGHooks.h"

#pragma mark - 全局状态

// 私有类前置声明：Logos 的 %hook 需要类名在编译期可见（否则只发警告，
// 但显式声明可以让类型检查真正生效）
@class CommonProduct, MitigationController;

static volatile BOOL     g_valveOpen = NO;

// 防暗屏命中计数（写进状态文件，用来证明 hook 真的被调用到）
static volatile int32_t  g_dimBlockCount  = 0;   // 成功拦下的发送次数
static volatile int32_t  g_dimCallCount   = 0;   // 方法被调用的总次数
static volatile int32_t  g_plistSeen      = 0;   // 看到热控 plist 的次数
static volatile int32_t  g_plistPatched   = 0;   // 真正改了内容的次数
static volatile int32_t  g_plistGateOff   = 0;   // 因开关/状态未就绪而跳过的次数
static volatile int32_t  g_flatKeys       = 0;   // 真正被拉平的亮度阶梯条目数
static volatile BOOL     g_charging  = NO;   // 系统认为正在充电（会因限流变成 false）
static volatile BOOL     g_pluggedIn = NO;   // 插着电源（限流判断只认这个）
static dispatch_source_t g_timer     = NULL;

static TGCurveState      g_curve;
static double            g_lastTick = 0;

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
static BOOL tg_charge_priority_release(void);      // 前向声明
static NSMutableArray<NSString *> *tg_events(void); // 前向声明
static void tg_log_event(NSString *fmt, ...);       // 前向声明
static NSMutableArray<NSString *> *tg_recent_samples(void);
static void tg_recent_push(double bat, double die, NSInteger allowed,
                           BOOL charging, BOOL valve, uint32_t guard);

static NSInteger tg_allowed_mhz(void) {
    TGConfig *c = TGConfig.shared;
    if (!c.enabled) return -1;
    if (g_valveOpen) return -1;
    if (tg_charge_priority_release()) return -1;   // 插电且电池热 → 让位

    BOOL throttle = [c throttleActive];
    // 同样用「插着电源」而不是「系统认为在充电」：限流到 15W 时 IsCharging
    // 可能翻成 false，用它会让我们自己的降频代偿忽开忽关。
    BOOL curve    = [c curveActive] && g_pluggedIn;

    if (!throttle && !curve) return -1;

    NSInteger mhz = c.hardwareMaxMHz;

    // 充电曲线对 CPU 的作用（L4 兜底 + 减少发热源）
    if (curve) {
        double t = TGSensorBatteryTemperature();
        if (t != TG_TEMP_UNKNOWN) {
            // 用曲线同一条线，把瓦数比例映射到频率比例：
            // 15W 地板 → 不额外压频（系统自己会调），满速 → 满频
            double full  = c.chargeFullW;
            double floorW = c.chargeFloorW;
            double span  = (c.chargeStopC - c.chargeStartC);
            double f = span > 0.5 ? (c.chargeStopC - t) / span : 1.0;
            if (f < 0.0) f = 0.0;
            if (f > 1.0) f = 1.0;
            double watts = floorW + (full - floorW) * f;   // 与 TGCurveWattsAt 同一模型

            // 只在执行梯子退到 L4（无法限流）时才用降频代偿，
            // 能限流时压低充电功率已经够了，不必牺牲性能
            if (TGCharger.shared.level == TGActuatorThermal) {
                double ratio = full > 0 ? watts / full : 1.0;
                if (ratio < 0.0) ratio = 0.0;
                if (ratio > 1.0) ratio = 1.0;
                // 最低压到标称的 45%：再低系统会明显卡顿，且对降温边际收益很小
                if (ratio < 0.45) ratio = 0.45;
                NSInteger curved = (NSInteger)(c.hardwareMaxMHz * ratio);
                if (curved < mhz) mhz = curved;
            }
        }
    }

    return mhz;
}

// 充电优先让位。
//
// 防降频类插件造成「插上充电器却不充电」的机制：把 CPU 钉在满频 → 发热更大
// → 电池温度上升 → 触发电池管理的停充保护（ChargerData.NotChargingReason=256）。
// 这不是插件直接改充电，而是把机器烧热了让系统自己停充。
//
// 这里做一个让位：插着电且电池接近停充阈值时，主动放弃接管，让系统自己降频散热，
// 温度回落再恢复接管。带 1.5°C 回差，避免在阈值附近反复横跳。
#define TG_CHARGE_RELEASE_C   38.5   // 到这就让位（低于停充阈值约 39–40°C）
#define TG_CHARGE_RESUME_C    37.5   // 降到这才恢复接管（回差 1°C）

static BOOL tg_charge_priority_release(void) {
    TGConfig *c = TGConfig.shared;
    if (!c.enabled) return NO;
    if (!g_pluggedIn) return NO;

    double b = TGSensorBatteryTemperature();
    if (b == TG_TEMP_UNKNOWN) return NO;

    static BOOL released = NO;
    if (!released && b >= TG_CHARGE_RELEASE_C) {
        released = YES;
        TGInfo(@"电池 %.1f°C 接近停充阈值 → 放弃接管，让系统散热保充电", b);
        tg_log_event(@"充电让位 ON（电池 %.1f°C）", b);
    } else if (released && b <= TG_CHARGE_RESUME_C) {
        released = NO;
        TGInfo(@"电池 %.1f°C 已回落 → 恢复接管", b);
        tg_log_event(@"充电让位 OFF（电池 %.1f°C）", b);
    }
    return released;
}

// 是否处于「可以接管」状态。
// 三道闸：总开关、安全阀（瞬时）、保护开关（锁存）。
// 任何一道不通过都原样放行系统 —— 这是整个插件唯一的放行判定点。
static BOOL tg_should_block(void) {
    TGConfig *c = TGConfig.shared;
    if (!c.enabled) return NO;
    if (g_valveOpen) return NO;              // 安全阀：这一刻过热
    if (tg_charge_priority_release()) return NO;   // 插电且电池热 → 让位保充电
    if (TGSafety.shared.reasons != TGGuardNone) return NO;   // 保护开关：已跳闸
    return YES;
}

#pragma mark - 状态刷新

static void tg_refresh_state(void) {
    g_charging = TGSensorIsCharging();
    g_pluggedIn = TGSensorIsPluggedIn();

    // ① 安全阀（瞬时）
    BOOL now = TGSafeValveOpen();
    if (now != g_valveOpen) {
        g_valveOpen = now;
        if (now) {
            // 交还系统时，先把我们写过的充电限制恢复
            [TGCharger.shared restore];
            TGCurveReset(&g_curve);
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
        // 刚跳闸：立刻撤销充电限制并清曲线状态，杜绝残留
        [TGCharger.shared restore];
        TGCurveReset(&g_curve);
        tg_write_status(YES);
    }
}

#pragma mark - 充电曲线主循环

static void tg_tick_charge(void) {
    TGConfig *c = TGConfig.shared;
    double now = tg_now();
    double dt = g_lastTick > 0 ? (now - g_lastTick) : 0.0;
    g_lastTick = now;

    // 两条通路：
    //   manualMode —— 用户明确选了档位，直接钉在固定瓦数，不看温度
    //   curve      —— 按温度曲线算
    // 手动档位优先级更高，但同样受总开关/安全阀/保护开关约束。
    BOOL manualMode = [c manualChargeModeActive];
    BOOL curveMode  = [c curveActive];
    // 判断用「插着电源」而不是「系统认为在充电」。
    // 原因：把功率压到 7.5W / 2.5W 时，AppleSmartBattery 的 IsCharging 会翻成 false，
    // 若拿它做判断就会「撤销限制 → 功率回升 → 又在充电 → 再限制」无限震荡。
    BOOL wantLimit  = (manualMode || curveMode) && g_pluggedIn && tg_should_block();

    if (!wantLimit) {
        if (TGCharger.shared.appliedWatts > 0) {
            [TGCharger.shared restore];
            TGCurveReset(&g_curve);
            TGInfo(@"充电结束/关闭 → 限制已撤销");
        }
        return;
    }

    double battery = TGSensorBatteryTemperature();
    BOOL tempValid = (battery != TG_TEMP_UNKNOWN);
    double target = -1.0;

    if (manualMode) {
        // 手动档位
        target = TGChargeModeWatts(c.chargeMode);
        if (target < 0) target = c.chargeFullW;         // 理论上到不了这里
        // 满速档收敛到机型峰值
        if (c.chargeMode == TGChargeModeFull && target > c.chargeFullW)
            target = c.chargeFullW;
        // 静态上限依然生效
        if (c.chargeCapW > 0 && target > c.chargeCapW) target = c.chargeCapW;
    } else {
        // 曲线模式：读不到电池温度就什么都不做，交还系统
        if (!tempValid) {
            if (TGCharger.shared.appliedWatts > 0) [TGCharger.shared restore];
            return;
        }
        TGCurveParams p = {
            .startC    = c.chargeStartC,
            .startW    = c.chargeFullW,
            .stopC     = c.chargeStopC,
            .floorW    = c.chargeFloorW,
            .deadbandW = c.chargeDeadbandW,
            .slewDownWps = c.chargeSlewDownWps,
            .slewUpWps   = c.chargeSlewUpWps,
            .emaAlpha  = c.chargeEmaAlpha,
        };
        target = TGCurveStep(&g_curve, &p, battery, dt);
        if (c.chargeCapW > 0 && target > c.chargeCapW) target = c.chargeCapW;
    }

    TGActuatorLevel level = TGCharger.shared.level;
    if (level == TGActuatorNone) {
        level = [TGCharger.shared probe];
        TGInfo(@"充电执行层探测结果：%ld", (long)level);
    }

    // 手动档位（涓流/暂停）要突破 15W 地板，否则「暂停」会被抬回 15W 变成没生效
    TGChargerResult r = manualMode
        ? [TGCharger.shared applyWatts:target allowBelowFloor:YES]
        : [TGCharger.shared applyWatts:target];
    // 把写结果喂给保护开关：连续失败会锁存跳闸，不再"假装限流成功"
    if (r == TGChargerWriteFail) {
        [TGSafety.shared reportWrite:NO];
    } else if (r == TGChargerOK || r == TGChargerNoop) {
        [TGSafety.shared reportWrite:YES];
    }

    if (manualMode) {
        TGLog(@"manual mode %ld → %.1fW (L%ld applied=%ldmA)",
              (long)c.chargeMode, target, (long)level,
              (long)TGCharger.shared.appliedCurrentMA);
    } else {
        TGLog(@"curve: bat=%.1f°C ema=%.1f°C → %.1fW (L%ld applied=%ldmA)",
              battery, g_curve.emaC, target, (long)level,
              (long)TGCharger.shared.appliedCurrentMA);
    }
}

#pragma mark - 状态文件

static void tg_write_status_impl(void);   // 前向声明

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
    d[@"version"]       = TG_VERSION;
    {
        static double peak = -1;
        static double peakAt = 0;
        double b = TGSensorScreenBrightness();
        double now3 = tg_now();
        if (b > peak || (now3 - peakAt) > 60.0) { peak = b; peakAt = now3; }
        d[@"screenBrightness"] = @(b);
        d[@"screenBrightnessPeak"] = @(peak);      // 最近 60 秒峰值
        d[@"thermalStateRaw"]     = @(g_stateSeenRaw);
        d[@"thermalStateApplied"] = @(g_stateApplied);
        d[@"thermalStateBlocked"] = @(g_stateBlocks);
        d[@"notifSeen"]    = @(g_notifSeen);
        d[@"notifApplied"] = @(g_notifApplied);
        d[@"notifBlocks"]  = @(g_notifBlocks);
        if (g_cfLock && g_cfCounts) {
            [g_cfLock lock];
            d[@"cpuFreeHits"] = [g_cfCounts copy];
            [g_cfLock unlock];
        }
    }
    {
        static BOOL probed2 = NO;
        if (!probed2) { probed2 = YES; d[@"cpuFreeProbe"] = tg_cpufree_probe(); }
        static BOOL probed = NO;
        if (!probed) { probed = YES; d[@"brightProbe"] = TGBrightProbe(); }
        else { static NSArray *cached = nil; if (!cached) cached = TGBrightProbe(); d[@"brightProbe"] = cached; }
    }
    d[@"model"]         = c.modelName ?: @"?";
    d[@"mode"]          = @(c.mode);
    d[@"enabled"]       = @(c.enabled);
    d[@"hardwareMaxMHz"] = @(c.hardwareMaxMHz);
    d[@"allowedMHz"]    = @(allow > 0 ? allow : 0);
    d[@"charging"]      = @(g_charging);
    d[@"pluggedIn"]     = @(g_pluggedIn);
    d[@"curveActive"]   = @([c curveActive]);
    d[@"throttleActive"] = @([c throttleActive]);
    d[@"antiDim"]       = @([c dimActive]);
    d[@"valveOpen"]     = @(g_valveOpen);

    double die = TGSensorDieTemperature();
    double bat = TGSensorBatteryTemperature();
    if (die != TG_TEMP_UNKNOWN) d[@"dieC"]     = @(die);
    if (bat != TG_TEMP_UNKNOWN) d[@"batteryC"] = @(bat);

    if (g_curve.primed) {
        d[@"curveTargetW"] = @(g_curve.lastW);
        d[@"curveEmaC"]    = @(g_curve.emaC);
    }

    // 温控记录：主循环每 500ms 调一次，内部自己按 historyInterval 节流
    [[TGHistory shared] recordBatteryC:(bat == TG_TEMP_UNKNOWN ? -1.0 : bat)
                                  dieC:(die == TG_TEMP_UNKNOWN ? -1.0 : die)
                               targetW:(g_curve.primed ? g_curve.lastW : -1.0)
                               actualW:([TGCharger.shared currentWatts])
                             appliedMA:([TGCharger.shared appliedCurrentMA])
                                allowed:(allow)
                              charging:g_charging
                                 valve:g_valveOpen
                             guardMask:[TGSafety.shared reasons]
                             tempValid:(bat != TG_TEMP_UNKNOWN)];

    NSDictionary *diag = [TGCharger.shared diagnostics];
    for (NSString *k in diag) d[[@"charge_" stringByAppendingString:k]] = diag[k];

    NSDictionary *gdiag = [TGSafety.shared diagnostics];
    for (NSString *k in gdiag) d[k] = gdiag[k];
    d[@"guardEnabled"] = @(c.guardEnabled);

    d[@"manualMode"]   = @([c manualChargeModeActive]);
    d[@"chargeMode"]   = @(c.chargeMode);
    d[@"historyCount"] = @([[TGHistory shared] sampleCount]);
    d[@"dimCallCount"]  = @(g_dimCallCount);
    d[@"dimBlockCount"] = @(g_dimBlockCount);
    d[@"chargeRelease"] = @(tg_charge_priority_release());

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
    d[@"plistSeen"]     = @(g_plistSeen);
    d[@"plistPatched"]  = @(g_plistPatched);
    d[@"plistGateOff"]  = @(g_plistGateOff);
    d[@"flatKeys"]      = @(g_flatKeys);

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
        CFPreferencesSynchronize(mdom, CFSTR("mobile"), kCFPreferencesCurrentHost);
    }

    if (![d writeToFile:kStatusPath atomically:YES]) {
        // 沙盒进程写不了 /var/mobile（预期），静默降级到 CFPreferences
        CFStringRef dom = CFSTR("com.noct.thermalguard.status");
        for (NSString *k in d) {
            id v = d[k];
            if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]] ||
                [v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]]) {
                CFPreferencesSetAppValue((__bridge CFStringRef)k,
                                         (__bridge CFPropertyListRef)v, dom);
            }
        }
        CFPreferencesAppSynchronize(dom);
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
    TGInfo(@"CommonProduct 附着：%@ max=%ldMHz 满充=%.0fW",
           TGConfig.shared.modelName,
           (long)TGConfig.shared.hardwareMaxMHz,
           TGConfig.shared.chargeFullW);
    return r;
}

// 决策树终点。只吞「降频」这一路：
//   tryTakeAction 同时产出降频与降亮度动作，整段吞掉会让只开防暗屏的用户
//   白捡到防降频。所以这里只认防降频；防暗屏走下面的 calculateControlEffort
//   与背光数组拉平两条独立通路，互不牵连。
- (void)tryTakeAction {
    if (!tg_should_block() || ![TGConfig.shared throttleActive]) { %orig; return; }
    TGLog(@"tryTakeAction suppressed (throttle)");
}

// 注意：evaluateDecisionTree 与 calculateControlEffort:trigger: 在 iOS 16.5 的
// CommonProduct 上都不存在（探针实测 114 个方法里没有这两个 selector）。
// 对它们写 %hook 只会静默失效，所以已删除。

- (void)setThermalState:(int)state {
    // 关键：系统「进入热压力状态」是热降亮度的前提。
    // 原来这里只认防降频（throttleActive），导致「只开防暗屏」时系统照常升温降亮度
    // —— 实测 63°C 时屏幕仍会变暗。CPU Free 的做法是无条件拦，我们改为
    // 防降频或防暗屏任一开启即拦，这才是亮度保护真正生效的关键。
    TGConfig *c = TGConfig.shared;
    g_stateSeenRaw = state;
    if (tg_should_block() && ([c throttleActive] || [c dimActive]) && state != 0) {
        g_stateBlocks++;
        state = 0;
    }
    g_stateApplied = state;
    %orig(state);
}

// 防止系统把设备置于「热模拟模式」（CPU Free 也拦这一个）
- (void)putDeviceInThermalSimulationMode:(id)mode {
    if (tg_should_block() && ([TGConfig.shared throttleActive] || [TGConfig.shared dimActive])) {
        tg_cf_hit(@"putDeviceInThermalSimulationMode");
        return;                    // 直接不转交，保持真实热状态
    }
    %orig(mode);
}

// 顺路记录电池温度（保留原行为）
- (int)gasGaugeBatteryTemperature {
    int raw = %orig;
    if (raw > 0 && raw < 15000) TGSensorRecordBatteryCelsius(raw / 100.0);
    return raw;
}

// ② 防暗屏：真正让屏幕变暗的通路是「thermalmonitord 把最高温度发给显示驱动」，
// 驱动收到高温后自己压背光。iOS 16.5 上对应两个方法：
//    sendMaxTempToDisplayDriver:(int)temp
//    send2DGridTempsToDisplayDriver:(int *)grid
// 探针确认两者都存在（v20@0:8i16 / v24@0:8^i16）。拦掉它们即可阻止热降亮度。
- (void)sendMaxTempToDisplayDriver:(int)temp {
    g_dimCallCount++;
    TGConfig *c = TGConfig.shared;
    if (!c.enabled || g_valveOpen || ![c dimActive]) { %orig(temp); return; }
    g_dimBlockCount++;
    TGLog(@"sendMaxTempToDisplayDriver 拦截 (原本 %d)", temp);
}

- (void)send2DGridTempsToDisplayDriver:(int *)grid {
    g_dimCallCount++;
    TGConfig *c = TGConfig.shared;
    if (!c.enabled || g_valveOpen || ![c dimActive]) { %orig(grid); return; }
    g_dimBlockCount++;
    TGLog(@"send2DGridTempsToDisplayDriver 拦截");
}

// 关掉「向显示驱动上报温度」的总闸（更彻底的一层保险）
- (void)enableSendingMaxTempToDisplayDriver {
    g_dimCallCount++;
    TGConfig *c = TGConfig.shared;
    if (c.enabled && !g_valveOpen && [c dimActive]) {
        g_dimBlockCount++;
        TGLog(@"enableSendingMaxTempToDisplayDriver 拦截");
        return;
    }
    %orig;
}

// 第三层：热压力通知。backboardd / SpringBoard 收到 thermal mitigation
// 通知后会自己压背光（这条通路不经过上面的 display driver 温度）。
// 温度升高时它必然被调用，所以这也是判断「防暗屏有没有在干活」的探针。
- (void)emitThermalMitigationNotifications {
    g_dimCallCount++;
    TGConfig *c = TGConfig.shared;
    if (c.enabled && !g_valveOpen && [c dimActive]) {
        g_dimBlockCount++;
        TGLog(@"emitThermalMitigationNotifications 拦截");
        return;
    }
    %orig;
}

%end

#pragma mark - ① 防降频：执行层

// CPU Free 差异 2：拦热压力通知广播。iOS 16.5 上由 NotificationManager 承担，
// 签名实测 [v24@0:8Q16]（参数是 unsigned long long 热等级）。
// 拦住它 = SpringBoard 收不到热压力信使，就不会因此压亮度。
%hook NotificationManager
- (void)updateThermalNotification:(unsigned long long)level {
    tg_cf_hit(@"updateThermalNotification");
    g_notifSeen = level;
    unsigned long long out = level;
    if (level != 0 &&
        tg_should_block() && ([TGConfig.shared throttleActive] || [TGConfig.shared dimActive])) {
        out = 0;
        g_notifBlocks++;
        tg_log_event(@"拦热压力通知 level=%llu", (unsigned long long)level);
    }
    g_notifApplied = out;
    %orig(out);
}
%end

%hook MitigationController

- (void)setMaxCPUPowerTarget:(int)v useLegacyPath:(BOOL)legacy setProperty:(id)prop {
    NSInteger allow = tg_allowed_mhz();
    if (allow < 0) { %orig; return; }
    // 方向很重要：系统「热降频」是把这个目标往下调（v < allow），
    // 只夹「v 超过 allow」等于什么都没拦，防降频会完全失效。
    // 正确做法是把目标钉在 allow 上：
    //   v < allow → 抬回 allow（这才是防降频）
    //   v > allow → 夹到 allow（充电曲线的降频代偿）
    //   v == 0    → 系统在撤销限制，原样放行
    if (v > 0 && v != (int)allow) {
        TGLog(@"maxTarget %d → %ld", v, (long)allow);
        v = (int)allow;
    }
    %orig(v, legacy, prop);
}

// 注意：setCPUPowerCeiling/Floor 的参数单位是 mW（功耗），不是 MHz（频率）。
// 拿 MHz 上限去钳制 mW 值会造成 3000mW 被"钳"成 3780mW 这种反向错误，
// 所以这两个方法原样放行，不做任何钳制。频率通路已经由上面那条管住了。

// 0 = 不降档；仅在防降频生效时强制
- (void)setCPULevel:(int)v {
    if (tg_should_block() && [TGConfig.shared throttleActive]) v = 0;
    %orig(v);
}

#pragma mark - 与 CPU Free 5.2.0 对齐的补充 hook
// 以下签名全部来自本机实测 method encoding，不是猜的。
// 分工：
//   · 与「亮度/热压力」相关的（CPMS 抑制、热模拟模式）→ 防暗屏或防降频任一开启即生效
//   · 与「CPU/GPU 功耗」相关的 → 只在防降频开启时生效，避免平时干扰系统调度

// 关闭 CPMS 主动抑制：这一步不做，系统会自己把热压力抬上去，亮度跟着降
- (void)setCPMSMitigationsEnabled:(BOOL)enabled {
    if (tg_should_block() && ([TGConfig.shared throttleActive] || [TGConfig.shared dimActive])) {
        tg_cf_hit(@"setCPMSMitigationsEnabled");
        enabled = NO;
    }
    %orig(enabled);
}

- (void)setCPULowPowerTarget:(int)v {
    if (tg_should_block() && [TGConfig.shared throttleActive]) {
        tg_cf_hit(@"setCPULowPowerTarget");
        v = 0;                    // 0 = 不启用低功耗目标
    }
    %orig(v);
}

- (void)setPowerSaveActive:(BOOL)active {
    if (tg_should_block() && [TGConfig.shared throttleActive]) {
        tg_cf_hit(@"setPowerSaveActive");
        active = NO;
    }
    %orig(active);
}

- (void)setPowerSaveToken:(int)token {
    if (tg_should_block() && [TGConfig.shared throttleActive]) {
        tg_cf_hit(@"setPowerSaveToken");
        token = 0;
    }
    %orig(token);
}

- (void)setCPUPowerZoneTarget:(int)v {
    if (tg_should_block() && [TGConfig.shared throttleActive]) {
        tg_cf_hit(@"setCPUPowerZoneTarget");
        v = 0;
    }
    %orig(v);
}

- (void)setCPUPowerCeiling:(int)ceiling fromDecisionSource:(int)src {
    tg_cf_hit(@"setCPUPowerCeiling");      // 只计数，不钳制 mW 值（单位是毫瓦）
    %orig(ceiling, src);
}

- (void)setCPUPowerFloor:(int)floor fromDecisionSource:(int)src {
    tg_cf_hit(@"setCPUPowerFloor");
    %orig(floor, src);
}

- (void)setGPUPowerCeiling:(int)ceiling fromDecisionSource:(int)src {
    tg_cf_hit(@"setGPUPowerCeiling");
    %orig(ceiling, src);
}

- (void)setPackagePowerCeiling:(int)ceiling fromDecisionSource:(int)src {
    tg_cf_hit(@"setPackagePowerCeiling");
    %orig(ceiling, src);
}

%end

#pragma mark - ② 防暗屏（数组拉平部分）

static NSArray *tg_flatten(NSArray *arr) {
    if (![arr isKindOfClass:[NSArray class]] || arr.count < 2) return arr;
    id first = arr.firstObject;
    if (!first) return arr;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:arr.count];
    for (NSUInteger i = 0; i < arr.count; i++) [out addObject:first];
    return out;
}

static id tg_walk_backlight(id obj) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:dict.count];
        [dict enumerateKeysAndObjectsUsingBlock:^(id key, id val, BOOL *stop) {
            NSString *k = [key isKindOfClass:[NSString class]] ? (NSString *)key : nil;
            // 键名按 CPU Free 5.2.0 反汇编实测修正：它匹配的是小写
            // "brightness" 与 "backlight"（不是 BacklightBrightness/BacklightPower）。
            // 这两种键对应的都是「温度越高 → 亮度数组越压」的阶梯表，
            // 拉平成首元素等于关掉这条衰减曲线。
            BOOL isDimKey = k && ([k caseInsensitiveCompare:@"brightness"] == NSOrderedSame ||
                                  [k caseInsensitiveCompare:@"backlight"] == NSOrderedSame ||
                                  [k isEqualToString:@"BacklightBrightness"] ||
                                  [k isEqualToString:@"BacklightPower"]);
            if (isDimKey && [val isKindOfClass:[NSArray class]]) {
                g_flatKeys++;
                TGInfo(@"拉平亮度阶梯: key=%@ 原 %lu 项", k, (unsigned long)[(NSArray *)val count]);
                out[key] = tg_flatten((NSArray *)val);
            } else if ([val isKindOfClass:[NSDictionary class]] ||
                       [val isKindOfClass:[NSArray class]]) {
                out[key] = tg_walk_backlight(val);
            } else {
                out[key] = val;
            }
        }];
        return out;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
        for (id el in (NSArray *)obj) [out addObject:tg_walk_backlight(el)];
        return out;
    }
    return obj;
}

static __thread BOOL g_inPlistHook = NO;

%hook NSDictionary
+ (id)dictionaryWithContentsOfFile:(id)path {
    id result = %orig;
    TGConfig *c = TGConfig.shared;
    g_plistSeen++;
    if (g_inPlistHook || !c.enabled || g_valveOpen || ![c dimActive]) {
        g_plistGateOff++;
        return result;
    }
    if (![path isKindOfClass:[NSString class]]) return result;
    // 原判断只认 /System/Library/ThermalMonitor/，但该目录在 iOS 16.5 上不存在
    // （实测），所以等于永不放行。改成只要求是热控相关 plist 即可。
    // 实测 thermalmonitord 只加载这一个热控配置：
    //   /System/Library/ThermalMonitor/D73AP-Info.plist（iPhone 14 Pro 机型表）
    // 它确实含 brightness / backlight 键，是热降亮度的数据源。
    NSString *p = (NSString *)path;
    if (!([p containsString:@"/System/Library/ThermalMonitor/"] ||
          [p containsString:@"Thermal"] || [p containsString:@"thermal"] ||
          [p containsString:@"CPMS"] || [p containsString:@"Mitigation"])) return result;
    if (![result isKindOfClass:[NSDictionary class]]) return result;

    g_inPlistHook = YES;
    id patched = tg_walk_backlight(result);
    g_inPlistHook = NO;
    if (patched && patched != result) {
        g_dimBlockCount++;
        g_plistPatched++;
        TGInfo(@"热控配置已打补丁（亮度阶梯已拉平）：%@", [(NSString *)path lastPathComponent]);
        tg_log_event(@"防暗屏补丁 %@", [(NSString *)path lastPathComponent]);
    }
    return patched ?: result;
}
%end

#pragma mark - 初始化

static void tg_settings_changed(CFNotificationCenterRef c, void *o, CFStringRef n,
                                const void *obj, CFDictionaryRef u) {
    [TGConfig.shared reload];
    TGCurveReset(&g_curve);
    [TGCharger.shared restore];    // 参数变了就重来，避免旧限制残留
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
    NSString *line = [NSString stringWithFormat:@"%ld|%.1f|%.1f|%ld|%d|%d|%u",
        (long)[[NSDate date] timeIntervalSince1970],
        bat, die, (long)allowed, charging ? 1 : 0, valve ? 1 : 0, guard];
    NSMutableArray *a = tg_recent_samples();
    @synchronized (a) {
        [a addObject:line];
        while (a.count > 480) [a removeObjectAtIndex:0];   // 4 小时 @30s
    }
}

static uint64_t tg_prefs_fingerprint(void) {
    static CFStringRef keys[] = {
        CFSTR("enabled"), CFSTR("antiThrottle"), CFSTR("antiDim"),
        CFSTR("chargeCurve"), CFSTR("chargeModeEnabled"), CFSTR("chargeMode"),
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

static NSString *const kBootPath =
    @"/var/mobile/Library/Preferences/com.noct.thermalguard.boot.plist";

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
        TGErr(@"排查完执行 defaults delete com.noct.thermalguard.bootcount 即可恢复（或 dpkg -r com.noct.thermalguard）");
        TGErr(@"=======================================");
        return YES;
    }
    return NO;
}

%ctor {
    @autoreleasepool {
        // 第一件事：确认自己不是在一个崩溃循环里
        if (tg_boot_guard_tripped()) return;

        // DeviceMonitor 是延迟加载的私有框架：不先 dlopen，%init 会把 hook 装在 nil 类上
        NSString *dm = TGRootfsPath(@"/System/Library/PrivateFrameworks/DeviceMonitor.framework/DeviceMonitor");
        if (!dlopen(dm.UTF8String, RTLD_NOW | RTLD_GLOBAL))
            TGErr(@"dlopen DeviceMonitor 失败: %s", dlerror());

        %init;

        int selfTest = TGCurveSelfTest();
        if (selfTest != 0)
            TGErr(@"曲线自检失败（用例 %d）—— 曲线逻辑有 bug，请勿依赖", selfTest);
        else
            TGInfo(@"曲线自检通过");

        int guardTest = TGGuardSelfTest();
        if (guardTest != 0)
            TGErr(@"保护开关自检失败（用例 %d）—— 保护逻辑有 bug，已强制跳闸", guardTest);
        else
            TGInfo(@"保护开关自检通过");

        TGConfig *c = TGConfig.shared;
        TGInfo(@"就绪：mode=%ld throttle=%d dim=%d curve=%d %.1f→%.1f°C %.0f→%.0fW 阀=%d@%.0f°C",
               (long)c.mode, [c throttleActive], [c dimActive],
               [c curveActive], c.chargeStartC, c.chargeStopC,
               c.chargeFullW, c.chargeFloorW, c.safeValve, c.safeValveC);

        tg_refresh_state();
        tg_write_status(YES);

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL, tg_settings_changed,
            TG_NOTIFY_RELOAD, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        tg_log_event(@"启动 v%@ 执行层L4 enabled=%d antiThrottle=%d antiDim=%d",
                     TG_VERSION,
                     TGConfig.shared.enabled, TGConfig.shared.antiThrottle,
                     TGConfig.shared.antiDim);

        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (g_timer) {
            // 500ms：比温度传感器刷新（1s）快一倍，足够跟手又不会写风暴
            dispatch_source_set_timer(g_timer, DISPATCH_TIME_NOW,
                                      500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(g_timer, ^{
                // 充电异常监视：插着电但系统没在充，持续 2 分钟就记一条事件。
                // 用户反馈过「有充电图标但电流为 0，重插才好」，这条能留下证据。
                {
                    static BOOL lastPlugged = NO;
                    static double zeroSince = 0;
                    static BOOL loggedZero = NO;
                    if (g_pluggedIn != lastPlugged) {
                        lastPlugged = g_pluggedIn;
                        zeroSince = 0;
                        loggedZero = NO;
                        tg_log_event(g_pluggedIn ? @"充电器已插入" : @"充电器已拔出");
                    }
                    if (g_pluggedIn && !g_charging) {
                        if (zeroSince == 0) zeroSince = tg_now();
                        else if (!loggedZero && (tg_now() - zeroSince) >= 120.0) {
                            loggedZero = YES;
                            tg_log_event(@"插电但未充电 2 分钟（%.2fW 停充原因=%ld USB分配=%ldmA）",
                                         [TGCharger.shared currentWatts],
                                         (long)[TGCharger.shared notChargingReason],
                                         (long)[TGCharger.shared usbBusAllocation]);
                        }
                    } else {
                        zeroSince = 0;
                        loggedZero = NO;
                    }
                }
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
                tg_tick_charge();
                tg_write_status(NO);   // 内部节流到 2 秒，避免 IOKit 读风暴
            });
            dispatch_resume(g_timer);
        }
    }
}
static NSArray *tg_cpufree_probe(void) {
    NSMutableArray *out = [NSMutableArray array];
    return out;   // 签名已确认，不再探测
}


