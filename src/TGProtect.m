//
//  TGProtect.m —— 三件套执行层
//
//  结构：
//    · tg_valve                       —— 安全阀判定
//    · IORegistry "temperature"       —— 原始传感器读数
//    · IOServiceSetProperty hook      —— 属性写入过滤（防降亮度/防降频）
//    · IOConnectCallMethod hook       —— 温度服务调用过滤
//    · ObjC 方法钩子安装表             —— 覆盖 CommonProduct → ThermalManager
//                                        → MitigationController → ApplePPMCPU
//    · evaluateDecisionTree 拦截      —— 决策树整层拦断
//    · powerSaveActive 钉死
//    · setMaxCPUPowerTarget 钳到机型上限
//
//  设计说明：
//    1) 开关来源是 TGConfig：throttleActive 管防降频，dimActive 管防降亮度；
//       各功能只看自己那个键，没有总开关。
//    2) 不主动压低 CPU 上限，只在系统降频时把上限抬回机型水平。
//    3) 安全阀用原始传感器读数 69999（≈70.0°C），比 die 温度更贴近硬件。
//
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <IOKit/IOKitLib.h>
#import <os/lock.h>
#import <dlfcn.h>
#import <substrate.h>

#import "TGProtect.h"
#import "TGConfig.h"
#import "TGLog.h"
#import "TGSensor.h"     // TG_TEMP_UNKNOWN
#import "TGHooks.h"

#pragma mark - 常量（阈值由实测定出）

static const uint64_t kTGValveRaw        = 69999;   // ≈ 70.0°C（原始单位 1/1000°C）
static const double   kTGTempCacheTTL    = 1.5;     // 温度缓存有效期（秒）

#pragma mark - 状态

static os_unfair_lock gTempLock  = OS_UNFAIR_LOCK_INIT;
static double         gTempStamp = 0.0;             // 上次采样时间（CFAbsoluteTime）
static double         gTempC     = 0.0;             // 上次温度（°C）
static BOOL           gTempValid = NO;

static BOOL           gInstalled = NO;
static int            gHookCount = 0;

// 诊断计数
static volatile int32_t gHitThrottle   = 0;   // 防降频拦截次数（决策树/执行层合计）
static volatile int32_t gHitDim        = 0;   // 防降亮度拦截次数（IOKit 属性）
static volatile int32_t gHitNotif      = 0;   // 热通知改写次数
static volatile int32_t gHitIOKit      = 0;   // IOServiceSetProperty 命中次数
static volatile int32_t gHitConnect    = 0;   // IOConnectCallMethod 拦截次数
static volatile int32_t gSeenIOKit     = 0;   // IOServiceSetProperty 被调用次数
static volatile int32_t gNotifSeen     = 0;
static volatile int32_t gNotifApplied  = 0;

// 钩子自检状态（定义在这里，因为下面的钩子函数要用到）
static volatile int32_t gSelfTestRunning = 0;   // 1 = 自检进行中，钩子不要记账
static volatile int32_t gSelfTestHits    = 0;   // 自检期间钩子被命中的次数
static volatile int32_t gStateSeen     = -1;
static volatile int32_t gStateApplied  = -1;

#pragma mark - 开关

static BOOL tg_throttle_on(void) { return TGConfig.shared.throttleActive; }
static BOOL tg_dim_on(void)      { return TGConfig.shared.dimActive; }

// 安全阀判定：要不要把这一次调用还给系统
static BOOL tg_allow_system(void);

// 防降频类动作是否应被拦下
static BOOL tg_block_throttle(void) {
    return tg_throttle_on() && !tg_allow_system();
}
// 防降亮度类动作是否应被拦下
static BOOL tg_block_dim(void) {
    return tg_dim_on() && !tg_allow_system();
}
// 两者任一（热压力、热状态这类横跨两边的动作）
static BOOL tg_block_either(void) {
    return (tg_throttle_on() || tg_dim_on()) && !tg_allow_system();
}

#pragma mark - 温度读取

static BOOL tg_read_service_temperature(const char *service, uint64_t *out) {
    io_service_t svc = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching(service));
    if (!svc) return NO;

    CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, "temperature", kCFStringEncodingUTF8);
    CFTypeRef value = IORegistryEntryCreateCFProperty(svc, key, kCFAllocatorDefault, 0);
    BOOL ok = NO;
    if (value) {
        if (CFGetTypeID(value) == CFNumberGetTypeID()) {
            int64_t raw = 0;
            CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &raw);
            if (raw > 0) {
                *out = (uint64_t)raw;
                ok = YES;
            }
        }
        CFRelease(value);
    }
    CFRelease(key);
    IOObjectRelease(svc);
    return ok;
}

// IORegistry 的 "temperature" 单位不统一：有的机型是 1/1000°C，有的是 1/100°C。
// 写死除数会造成「安全阀永不打开」或「永远打开」，所以按合理区间反推。
static double tg_celsius_from_raw(uint64_t raw) {
    double milli = (double)raw / 1000.0;
    double centi = (double)raw / 100.0;
    BOOL milliOK = (milli >= 10.0 && milli <= 130.0);
    BOOL centiOK = (centi >= 10.0 && centi <= 130.0);
    if (milliOK && !centiOK) return milli;
    if (centiOK && !milliOK) return centi;
    if (milliOK && centiOK)  return milli;      // 两种单位都合理时取毫度值
    return TG_TEMP_UNKNOWN;
}

// 温度（°C）。首选 TGSensorDieTemperature（IOHID，项目内实测准确，内部有 1s 缓存），
// AppleARMPlatform/AppleSPU/pmu 只作兜底。
static double tg_temperature_celsius(void) {
    double now = CFAbsoluteTimeGetCurrent();

    os_unfair_lock_lock(&gTempLock);
    if (gTempValid && gTempStamp > 0.0 && (now - gTempStamp) < kTGTempCacheTTL) {
        double cached = gTempC;
        os_unfair_lock_unlock(&gTempLock);
        return cached;
    }
    os_unfair_lock_unlock(&gTempLock);

    double c = TGSensorDieTemperature();
    if (c == TG_TEMP_UNKNOWN) {
        uint64_t raw = 0;
        if (tg_read_service_temperature("AppleARMPlatform", &raw) ||
            tg_read_service_temperature("AppleSPU", &raw) ||
            tg_read_service_temperature("pmu", &raw)) {
            c = tg_celsius_from_raw(raw);
        }
    }

    os_unfair_lock_lock(&gTempLock);
    if (c != TG_TEMP_UNKNOWN) {
        gTempC = c;
        gTempStamp = now;
        gTempValid = YES;
    } else {
        gTempValid = NO;
    }
    os_unfair_lock_unlock(&gTempLock);

    return c;
}

double TGProtectTemperatureC(void) {
    return tg_temperature_celsius();
}

#pragma mark - 安全阀

BOOL TGProtectSafetyValveOpen(void) {
    TGConfig *cfg = TGConfig.shared;
    // 阀门被用户关掉 → 不再放行，整层接管
    if (!cfg.safeValve) return NO;

    double c = tg_temperature_celsius();
    if (c == TG_TEMP_UNKNOWN) return YES;        // 读不到 → 保守放行

    double threshold = cfg.safeValveC;
    if (threshold <= 0.0) threshold = (double)kTGValveRaw / 1000.0;   // 70.0
    return c > threshold;                        // 超阈值 ⇒ 放行
}

static BOOL tg_allow_system(void) {
    return TGProtectSafetyValveOpen();
}

// 对外：YES = 让系统按自己的逻辑走（安全阀打开 / 读温失败）
BOOL TGProtectAllowsSystem(void) {
    return tg_allow_system();
}

#pragma mark - 通用计数

static void tg_hit(const char *name) {
    (void)name;
}

#pragma mark - 钩子安装工具

static BOOL tg_hook(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls || !sel) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;
    IMP old = method_getImplementation(method);
    if (original) *original = old;
    MSHookMessageEx(cls, sel, replacement, original);
    gHookCount++;
    return YES;
}

#pragma mark - CommonProduct

static void (*orig_tryTakeAction)(id, SEL);
static void (*orig_simulateLightThermalPressure)(id, SEL);
static void (*orig_updatePowerzoneTelemetry)(id, SEL);
static void (*orig_setThermalState)(id, SEL, int);
static void (*orig_putDeviceInThermalSimulationMode)(id, SEL, id);

// 决策树终点：防降频开启且阀门未开 → 整段吞掉
static void tg_rep_tryTakeAction(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; tg_hit("tryTakeAction"); return; }
    if (orig_tryTakeAction) orig_tryTakeAction(self, _cmd);
}

static void tg_rep_simulateLightThermalPressure(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_simulateLightThermalPressure) orig_simulateLightThermalPressure(self, _cmd);
}

static void tg_rep_updatePowerzoneTelemetry(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_updatePowerzoneTelemetry) orig_updatePowerzoneTelemetry(self, _cmd);
}

// 热状态：任一功能开启即钉在 0（系统「进入热压力」是降亮度的前提）
static void tg_rep_setThermalState(id self, SEL _cmd, int state) {
    gStateSeen = state;
    int out = state;
    if (state != 0 && tg_block_either()) { out = 0; gHitThrottle++; }
    gStateApplied = out;
    if (orig_setThermalState) orig_setThermalState(self, _cmd, out);
}

// 热模拟模式：直接不转交，保持真实热状态
static void tg_rep_putDeviceInThermalSimulationMode(id self, SEL _cmd, id mode) {
    if (tg_block_either()) { gHitThrottle++; return; }
    if (orig_putDeviceInThermalSimulationMode) orig_putDeviceInThermalSimulationMode(self, _cmd, mode);
}

#pragma mark - ThermalManager

static void (*orig_evaluateDecisionTree)(id, SEL);
static void (*orig_tm_updateThermalNotification)(id, SEL, id);
static float (*orig_getReleaseRateForComponent)(id, SEL, id);
static id (*orig_getBatteryServiceSuggestion)(id, SEL, id);

static void tg_rep_evaluateDecisionTree(id self, SEL _cmd) {
    if (tg_block_throttle()) {
        gHitThrottle++;
        TGLog(@"[TGProtect] 阻止决策树评估 (evaluateDecisionTree)");
        return;
    }
    if (orig_evaluateDecisionTree) orig_evaluateDecisionTree(self, _cmd);
}

static void tg_rep_tm_updateThermalNotification(id self, SEL _cmd, id notification) {
    if (tg_block_either()) {
        gHitNotif++;
        gNotifSeen++;
        TGLog(@"[TGProtect] 阻止热通知: %@", notification);
        return;
    }
    gNotifApplied++;
    if (orig_tm_updateThermalNotification) orig_tm_updateThermalNotification(self, _cmd, notification);
}

// 释放速率减半
static float tg_rep_getReleaseRateForComponent(id self, SEL _cmd, id component) {
    float rate = orig_getReleaseRateForComponent ? orig_getReleaseRateForComponent(self, _cmd, component) : 0.0f;
    if (tg_block_throttle() && rate > 0.5f) {
        gHitThrottle++;
        rate *= 0.5f;
    }
    return rate;
}

// 散热建议：屏蔽提醒开启时返回 nil
static id tg_rep_getBatteryServiceSuggestion(id self, SEL _cmd, id arg) {
    id suggestion = orig_getBatteryServiceSuggestion ? orig_getBatteryServiceSuggestion(self, _cmd, arg) : nil;
    if (tg_block_dim()) {
        gHitDim++;
        return nil;
    }
    return suggestion;
}

#pragma mark - NotificationManager（iOS 16.5 的承载者）

static void (*orig_nm_updateThermalNotification)(id, SEL, unsigned long long);

static void tg_rep_nm_updateThermalNotification(id self, SEL _cmd, unsigned long long level) {
    unsigned long long out = level;
    if (level != 0 && tg_block_either()) {
        out = 0;
        gHitNotif++;
        TGLog(@"[TGProtect] 拦热压力通知 level=%llu", level);
    }
    gNotifSeen++;
    if (out == level) gNotifApplied++;
    if (orig_nm_updateThermalNotification) orig_nm_updateThermalNotification(self, _cmd, out);
}

#pragma mark - ThermalControl

static BOOL (*orig_tc_powerSaveActive)(id, SEL);
static void (*orig_tc_setPowerSaveActive)(id, SEL, BOOL);
static void (*orig_tc_setPowerSaveToken)(id, SEL, id);
static float (*orig_calculateControlEffort)(id, SEL, id, id);
static void (*orig_actionComponentControl)(id, SEL);
static void (*orig_readReleaseRateForAllComponents)(id, SEL);
static id   (*orig_tc_initForFastLoop)(id, SEL, BOOL, BOOL, id, id);
static id   (*orig_tc_initWithParams)(id, SEL, id);

// 防温控模式：固定报告「未处于省电」，避免系统因此进入省电档
static BOOL tg_rep_tc_powerSaveActive(id self, SEL _cmd) {
    if (tg_block_throttle()) return NO;
    return orig_tc_powerSaveActive ? orig_tc_powerSaveActive(self, _cmd) : NO;
}

static void tg_rep_tc_setPowerSaveActive(id self, SEL _cmd, BOOL active) {
    if (tg_block_throttle()) active = NO;
    if (orig_tc_setPowerSaveActive) orig_tc_setPowerSaveActive(self, _cmd, active);
}

static void tg_rep_tc_setPowerSaveToken(id self, SEL _cmd, id token) {
    if (orig_tc_setPowerSaveToken) orig_tc_setPowerSaveToken(self, _cmd, token);
}

// 控制力度减半
static float tg_rep_calculateControlEffort(id self, SEL _cmd, id component, id trigger) {
    float effort = orig_calculateControlEffort ? orig_calculateControlEffort(self, _cmd, component, trigger) : 0.0f;
    if (tg_block_throttle()) {
        gHitThrottle++;
        effort *= 0.5f;
    }
    return effort;
}

static void tg_rep_actionComponentControl(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_actionComponentControl) orig_actionComponentControl(self, _cmd);
}

static void tg_rep_readReleaseRateForAllComponents(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_readReleaseRateForAllComponents) orig_readReleaseRateForAllComponents(self, _cmd);
}

static id tg_rep_tc_initForFastLoop(id self, SEL _cmd, BOOL fast, BOOL noDisplay, id ps, id pz) {
    return orig_tc_initForFastLoop ? orig_tc_initForFastLoop(self, _cmd, fast, noDisplay, ps, pz) : nil;
}

static id tg_rep_tc_initWithParams(id self, SEL _cmd, id params) {
    return orig_tc_initWithParams ? orig_tc_initWithParams(self, _cmd, params) : nil;
}

#pragma mark - ApplePPMCPU

static void (*orig_setCPULevel)(id, SEL, int);
static void (*orig_ppm_updateCPU)(id, SEL);

static void tg_rep_setCPULevel(id self, SEL _cmd, int level) {
    // 档位由决策树 + setMaxCPUPowerTarget 管，这里原样放行
    if (orig_setCPULevel) orig_setCPULevel(self, _cmd, level);
}

static void tg_rep_ppm_updateCPU(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_ppm_updateCPU) orig_ppm_updateCPU(self, _cmd);
}

#pragma mark - MitigationController

static int64_t (*orig_setMaxCPUPowerTarget)(id, SEL, int64_t, BOOL, BOOL);
static void (*orig_setCPULowPowerTarget)(id, SEL, int64_t);
static void (*orig_setCPUPowerCeiling)(id, SEL, int64_t, id);
static void (*orig_setCPUPowerFloor)(id, SEL, int64_t, id);
static void (*orig_setCPUPowerZoneTarget)(id, SEL, int64_t);
static void (*orig_setPackageLowPowerTarget)(id, SEL);
static void (*orig_mc_updateCPU)(id, SEL);
static void (*orig_mc_updateGPU)(id, SEL);
static void (*orig_mc_updatePackage)(id, SEL);
static void (*orig_setCPMSMitigationsEnabled)(id, SEL, BOOL);

// 机型上限（MHz），由 TGConfig 的机型表算出
static int64_t tg_hardware_max_mhz(void) {
    NSInteger mhz = TGConfig.shared.hardwareMaxMHz;
    return mhz > 0 ? (int64_t)mhz : 0;
}

// 上限钳制：v > 上限 → 压到上限；v 为 0 表示系统撤销限制，原样放行
static int64_t tg_clamp_target(int64_t v) {
    int64_t maxMHz = tg_hardware_max_mhz();
    if (v > 0 && maxMHz > 0 && v > maxMHz) v = maxMHz;
    return v;
}

static void tg_rep_setMaxCPUPowerTarget(id self, SEL _cmd, int64_t v, BOOL legacy, BOOL setProperty) {
    if (tg_throttle_on()) {
        int64_t clamped = tg_clamp_target(v);
        if (clamped != v) { gHitThrottle++; TGLog(@"[TGProtect] maxTarget %lld → %lld", v, clamped); }
        v = clamped;
    }
    if (orig_setMaxCPUPowerTarget) orig_setMaxCPUPowerTarget(self, _cmd, v, legacy, setProperty);
}

static void tg_rep_setCPULowPowerTarget(id self, SEL _cmd, int64_t v) {
    if (tg_block_throttle()) { gHitThrottle++; v = 0; }
    if (orig_setCPULowPowerTarget) orig_setCPULowPowerTarget(self, _cmd, v);
}

// 参数单位是 mW（实测），用 MHz 上限钳会把 8000mW 钳成 3230mW —— 反而伤性能
static void tg_rep_setCPUPowerCeiling(id self, SEL _cmd, int64_t v, id src) {
    if (orig_setCPUPowerCeiling) orig_setCPUPowerCeiling(self, _cmd, v, src);
}

// 同上，mW，不做钳制
static void tg_rep_setCPUPowerFloor(id self, SEL _cmd, int64_t v, id src) {
    if (orig_setCPUPowerFloor) orig_setCPUPowerFloor(self, _cmd, v, src);
}

static void tg_rep_setCPUPowerZoneTarget(id self, SEL _cmd, int64_t v) {
    if (tg_block_throttle()) { gHitThrottle++; v = 0; }
    if (orig_setCPUPowerZoneTarget) orig_setCPUPowerZoneTarget(self, _cmd, v);
}

static void tg_rep_setPackageLowPowerTarget(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_setPackageLowPowerTarget) orig_setPackageLowPowerTarget(self, _cmd);
}

static void tg_rep_mc_updateCPU(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_mc_updateCPU) orig_mc_updateCPU(self, _cmd);
}
static void tg_rep_mc_updateGPU(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_mc_updateGPU) orig_mc_updateGPU(self, _cmd);
}
static void tg_rep_mc_updatePackage(id self, SEL _cmd) {
    if (tg_block_throttle()) { gHitThrottle++; return; }
    if (orig_mc_updatePackage) orig_mc_updatePackage(self, _cmd);
}

static void tg_rep_setCPMSMitigationsEnabled(id self, SEL _cmd, BOOL enabled) {
    if (tg_block_either()) { gHitThrottle++; enabled = NO; }
    if (orig_setCPMSMitigationsEnabled) orig_setCPMSMitigationsEnabled(self, _cmd, enabled);
}

#pragma mark - IOKit 层

typedef kern_return_t (*TGIOKitSetPropertyFn)(io_service_t, CFStringRef, CFTypeRef);
static TGIOKitSetPropertyFn orig_IOServiceSetProperty = NULL;

typedef kern_return_t (*TGIOKitOpenFn)(io_service_t, task_port_t, uint32_t, io_connect_t *);
static TGIOKitOpenFn orig_IOServiceOpen = NULL;

typedef kern_return_t (*TGIOKitCallMethodFn)(io_connect_t, uint32_t, const uint64_t *, uint32_t,
                                             const void *, size_t, uint64_t *, uint32_t *,
                                             void *, size_t *);
static TGIOKitCallMethodFn orig_IOConnectCallMethod = NULL;

// 记账：哪些连接来自 AppleSPU（温度服务）
#define TG_MAX_CONNS 64
static struct { io_connect_t conn; uint8_t isSPU; } gConns[TG_MAX_CONNS];
static int gConnCount = 0;

static BOOL tg_string_contains(NSString *haystack, NSArray<NSString *> *needles) {
    if (!haystack) return NO;
    for (NSString *needle in needles) {
        if ([haystack rangeOfString:needle].location != NSNotFound) return YES;
    }
    return NO;
}

// 亮度类属性：命中即拦
//
// 只保留四个必需的。曾经误加过 sleep/wake/powerstate：
//   IORegistryEntrySetCFProperty 是通用属性写入，吞掉 powerstate 之后
//   自动息屏和抬手亮屏会一起失效 —— 那是"防暗屏"顺手把屏幕钉死。
static NSArray<NSString *> *tg_brightness_keys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[ @"brightness", @"backlight", @"displaystatus", @"blank" ];
    });
    return keys;
}

// 降频类属性
static NSArray<NSString *> *tg_throttle_keys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[ @"thermal", @"mitigat", @"throttle", @"reduce",
                  @"limit", @"target", @"pressure", @"hot" ];
    });
    return keys;
}

static kern_return_t tg_rep_IOServiceSetProperty(io_service_t service, CFStringRef key, CFTypeRef value) {
    gSeenIOKit++;
    @try {
        NSString *name = [(__bridge NSString *)key lowercaseString];
        BOOL blocked = NO;

        if (tg_block_dim() && tg_string_contains(name, tg_brightness_keys())) {
            blocked = YES;
            gHitDim++;
            gHitIOKit++;
        } else if (tg_block_throttle() && tg_string_contains(name, tg_throttle_keys())) {
            blocked = YES;
            gHitThrottle++;
            gHitIOKit++;
        }
        if (blocked) {
            TGLog(@"[TGProtect] 拦截属性写入: %@", name);
            return KERN_SUCCESS;    // 假装成功，实际不落地
        }
    } @catch (NSException *e) {
        TGErr(@"[TGProtect] IOServiceSetProperty 异常: %@", e);
    }
    return orig_IOServiceSetProperty ? orig_IOServiceSetProperty(service, key, value) : KERN_FAILURE;
}

static kern_return_t tg_rep_IOServiceOpen(io_service_t service, task_port_t task, uint32_t type, io_connect_t *conn) {
    kern_return_t kr = orig_IOServiceOpen ? orig_IOServiceOpen(service, task, type, conn) : KERN_FAILURE;
    if (kr != KERN_SUCCESS) return kr;

    char name[128] = {0};
    uint8_t isSPU = 0;
    if (IORegistryEntryGetName(service, name) == KERN_SUCCESS && strcmp(name, "AppleSPU") == 0) isSPU = 1;

    // IOConnectCallMethod 的首参是「连接句柄」（IOServiceOpen 出参），不是 service。
    // 这里记错会让 AppleSPU 过滤永远不命中。
    io_connect_t handle = (conn && *conn) ? *conn : service;
    if (gConnCount < TG_MAX_CONNS) {
        gConns[gConnCount].conn = handle;
        gConns[gConnCount].isSPU = isSPU;
        gConnCount++;
    }
    return kr;
}

static BOOL tg_conn_is_spu(io_connect_t conn) {
    for (int i = 0; i < gConnCount; i++) {
        if (gConns[i].conn == conn) return gConns[i].isSPU != 0;
    }
    return NO;
}

static kern_return_t tg_rep_IOConnectCallMethod(io_connect_t conn, uint32_t selector,
                                                const uint64_t *input, uint32_t inputCnt,
                                                const void *inputStruct, size_t inputStructCnt,
                                                uint64_t *output, uint32_t *outputCnt,
                                                void *outputStruct, size_t *outputStructCnt) {
    if (tg_block_either() && tg_conn_is_spu(conn)) {
        // selector 高 4 位为 6 的那组是读取通路，放行；其余（限频/写属性）拦下
        if ((selector & ~0xFu) != 0x60) {
            gHitConnect++;
            TGLog(@"[TGProtect] 拦截温度服务调用 selector=0x%x", selector);
            return KERN_SUCCESS;
        }
    }
    return orig_IOConnectCallMethod(conn, selector, input, inputCnt, inputStruct, inputStructCnt,
                                    output, outputCnt, outputStruct, outputStructCnt);
}

// ── 真正的亮度写入点 ────────────────────────────────────────────────
//
// thermalmonitord 里数出来的关键字符串（本机 16.5.1 实测）：
//   IOServiceSetProperty            0   ← 之前钩的是这个，进程根本不调用
//   IORegistryEntrySetCFProperty    1   ← 实际写入点
//   BrightnessSystemClient          2
//   setProperty:forKey:             1
//   MaxBrightness / BrightnessWeakCap / ClampPerfCapBL
//
// 两条都要拦：IOKit 那条管底层属性，ObjC 那条管 CPMS 算出来的 nits 上限。

typedef kern_return_t (*TGRegistrySetPropFn)(io_registry_entry_t, CFStringRef, CFTypeRef);
static TGRegistrySetPropFn orig_IORegistryEntrySetCFProperty = NULL;

static kern_return_t tg_rep_IORegistryEntrySetCFProperty(io_registry_entry_t entry,
                                                         CFStringRef key, CFTypeRef value) {
    // 自检调用不计入真实流量，否则状态里的计数器会被自己打脏
    if (gSelfTestRunning) gSelfTestHits++; else gSeenIOKit++;
    @try {
        if (key && CFGetTypeID(key) == CFStringGetTypeID()) {
            NSString *name = [(__bridge NSString *)key lowercaseString];
            BOOL blocked = NO;
            if (tg_block_dim() && tg_string_contains(name, tg_brightness_keys())) {
                blocked = YES;
                if (!gSelfTestRunning) { gHitDim++; gHitIOKit++; }
            } else if (tg_block_throttle() && tg_string_contains(name, tg_throttle_keys())) {
                blocked = YES;
                if (!gSelfTestRunning) { gHitThrottle++; gHitIOKit++; }
            }
            if (blocked) {
                TGLog(@"[TGProtect] 拦截 IORegistry 属性写入: %@", name);
                return KERN_SUCCESS;      // 假装成功，不落地
            }
        }
    } @catch (NSException *e) {
        TGErr(@"[TGProtect] IORegistryEntrySetCFProperty 异常: %@", e);
    }
    return orig_IORegistryEntrySetCFProperty
         ? orig_IORegistryEntrySetCFProperty(entry, key, value)
         : KERN_FAILURE;
}

// BrightnessSystemClient：thermalmonitord 用它把 ClampPerfCapBL 算出来的
// nits 上限写下去（MaxBrightness / BrightnessWeakCap）。这里返回 YES 假装写成功。
static BOOL (*orig_bs_setProperty_forKey)(id, SEL, id, id);
static BOOL (*orig_bs_setProperty_withKey_andDisplay)(id, SEL, id, id, id);

static BOOL tg_key_is_brightness(id key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    NSString *name = [(NSString *)key lowercaseString];
    if ([name rangeOfString:@"brightness"].location != NSNotFound) return YES;
    if ([name rangeOfString:@"nits"].location != NSNotFound)       return YES;
    if ([name rangeOfString:@"weakcap"].location != NSNotFound)    return YES;
    if ([name rangeOfString:@"backlight"].location != NSNotFound)  return YES;
    return NO;
}

static BOOL tg_rep_bs_setProperty_forKey(id self, SEL _cmd, id value, id key) {
    if (gSelfTestRunning) gSelfTestHits++; else gSeenIOKit++;
    if (tg_block_dim() && tg_key_is_brightness(key)) {
        if (!gSelfTestRunning) { gHitDim++; gHitIOKit++; }
        TGLog(@"[TGProtect] 拦截亮度属性: %@", key);
        return YES;
    }
    return orig_bs_setProperty_forKey ? orig_bs_setProperty_forKey(self, _cmd, value, key) : NO;
}

static BOOL tg_rep_bs_setProperty_withKey_andDisplay(id self, SEL _cmd, id value, id key, id display) {
    if (gSelfTestRunning) gSelfTestHits++; else gSeenIOKit++;
    if (tg_block_dim() && tg_key_is_brightness(key)) {
        if (!gSelfTestRunning) { gHitDim++; gHitIOKit++; }
        TGLog(@"[TGProtect] 拦截亮度属性(display): %@", key);
        return YES;
    }
    return orig_bs_setProperty_withKey_andDisplay
         ? orig_bs_setProperty_withKey_andDisplay(self, _cmd, value, key, display) : NO;
}

// 注：1.0.52~1.0.56 这里还有一段「运行时枚举所有类、谁实现
// setBrightnessKey:value:/setProperty:forKey: 就钩谁」的代码。
//
// 删除依据（实测，非推测）：
//   • 它钩了 53 个类（状态里 supervisorHooks=53），累计命中 1 次（supervisorHits=1）。
//   • 同一时期 bkWriteSeen=0、dimBlockCount=0 —— 防暗屏实际起作用的是下面
//     IORegistryEntrySetCFProperty 那条 IOKit 通路，不是这 53 个 ObjC 钩子。
//   • 系统里不存在任何亮度相关的 ObjC 选择器，
//     只有 IOKit 属性关键词（brightness / backlight / displaystatus / brightnessProtection）。
//
// 结论：这 53 个钩子只增加崩溃面，不提供功能。收敛到 IOKit 层。

static void tg_install_brightness_hooks(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    void *reg = iokit ? dlsym(iokit, "IORegistryEntrySetCFProperty") : NULL;
    if (reg) {
        MSHookFunction(reg, (void *)tg_rep_IORegistryEntrySetCFProperty,
                       (void **)&orig_IORegistryEntrySetCFProperty);
        gHookCount++;
        TGInfo(@"[TGProtect] IORegistryEntrySetCFProperty hook 已安装");
    } else {
        TGErr(@"[TGProtect] 未找到 IORegistryEntrySetCFProperty");
    }

    // 类必须先 dlopen 进来，否则 objc_getClass 返回 Nil、钩子装到 nil 上。
    void *cb = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
                      RTLD_NOW | RTLD_GLOBAL);
    if (!cb) TGErr(@"[TGProtect] dlopen CoreBrightness 失败: %s", dlerror());
    Class bs = objc_getClass("BrightnessSystemClient");
    if (bs) {
        Method m1 = class_getInstanceMethod(bs, NSSelectorFromString(@"setProperty:forKey:"));
        if (m1) {
            IMP old = method_getImplementation(m1);
            MSHookMessageEx(bs, NSSelectorFromString(@"setProperty:forKey:"),
                            (IMP)tg_rep_bs_setProperty_forKey, &old);
            orig_bs_setProperty_forKey = (void *)old;
            gHookCount++;
        }
        Method m2 = class_getInstanceMethod(bs,
                    NSSelectorFromString(@"setProperty:withKey:andDisplay:"));
        if (m2) {
            IMP old = method_getImplementation(m2);
            MSHookMessageEx(bs, NSSelectorFromString(@"setProperty:withKey:andDisplay:"),
                            (IMP)tg_rep_bs_setProperty_withKey_andDisplay, &old);
            orig_bs_setProperty_withKey_andDisplay = (void *)old;
            gHookCount++;
        }
        TGInfo(@"[TGProtect] BrightnessSystemClient hook 已安装 (%s%s)", m1 ? "setProperty " : "",
               m2 ? "withKey" : "");
    } else {
        TGErr(@"[TGProtect] 未找到 BrightnessSystemClient");
    }
}

// ── 热控配置表改写 ─────────────────────────────────────────────────
//
// 步骤：
//
//   1) dlopen  DeviceMonitor.framework，dlsym 出 "_getConfigurationFor"
//   2) MSHookFunction 挂上去
//   3) 从返回的配置里取这五个阈值字典：
//        thermalThresholds
//        dieTemperatureThresholds
//        skinTemperatureThresholds
//        componentTemperatureThresholds
//        hotTemperatureThresholds
//   4) 逐个值改写：是 NSNumber 就取原值 +5000 再包回 NSNumber 写回；
//      其余类型原样保留。
//
// 热控阈值单位 1/1000 °C，+5000 = 每个阈值抬高 5°C。
// 阈值抬高后系统不会走到「该压亮度」那一步 —— 上游不触发，不需要下游拦。

typedef id (*TGGetConfigFn)(id, id, id, id);
static TGGetConfigFn orig_getConfigurationFor = NULL;

static volatile int32_t gConfigHookInstalled = 0;
static volatile int32_t gConfigDlopenOK = 0;    // 1=框架加载成功
static volatile int32_t gConfigDlsymOK  = 0;    // 1=符号找到
static char gConfigErr[160] = {0};              // 失败原因
static volatile int32_t gConfigPatchCalls   = 0;
static volatile int32_t gConfigPatchValues  = 0;
static char gConfigKeys[192] = {0};

// 五个阈值字典的键名，一个不多一个不少
static NSArray<NSString *> *tg_threshold_keys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[ @"thermalThresholds",
                  @"dieTemperatureThresholds",
                  @"skinTemperatureThresholds",
                  @"componentTemperatureThresholds",
                  @"hotTemperatureThresholds" ];
    });
    return keys;
}

static void tg_config_note(NSString *key) {
    if (!key) return;
    size_t used = strlen(gConfigKeys);
    if (used + key.length + 2 >= sizeof(gConfigKeys)) return;
    if (strstr(gConfigKeys, key.UTF8String)) return;
    if (used > 0) strncat(gConfigKeys, ",", sizeof(gConfigKeys) - used - 1);
    strncat(gConfigKeys, key.UTF8String, sizeof(gConfigKeys) - strlen(gConfigKeys) - 1);
}

// 只在五个阈值字典里，把 NSNumber 一律 +5000。
// 不加区间判断、不加键名匹配 —— 那是 1.0.54 我自己发明的东西，删掉。
static int tg_bump_threshold_dict(NSMutableDictionary *top, NSString *key) {
    id sub = top[key];
    if (![sub isKindOfClass:[NSDictionary class]]) return 0;

    NSMutableDictionary *m = [sub mutableCopy];
    int n = 0;
    for (id k in [m allKeys]) {
        id v = m[k];
        if ([v isKindOfClass:[NSNumber class]]) {
            m[k] = @([v intValue] + 5000);      // 原值 + 5000
            n++;
        }
    }
    if (n > 0) {
        top[key] = m;
        tg_config_note(key);
    }
    return n;
}

static id tg_rep_getConfigurationFor(id a1, id a2, id a3, id a4) {
    id result = orig_getConfigurationFor ? orig_getConfigurationFor(a1, a2, a3, a4) : nil;
    if (!result) return result;

    gConfigPatchCalls++;          // 只要被调用就记，先确认这条路通不通

    if (![result isKindOfClass:[NSDictionary class]]) return result;
    if (!tg_dim_on() && !tg_throttle_on()) return result;

    @try {
        NSMutableDictionary *copy = [result mutableCopy];
        if (!copy) return result;

        int total = 0;
        for (NSString *k in tg_threshold_keys()) total += tg_bump_threshold_dict(copy, k);

        if (total > 0) {
            gConfigPatchValues += total;
            TGInfo(@"[TGProtect] 热控阈值 +5°C：%d 项（%s）", total, gConfigKeys);
        }
        return copy;
    } @catch (NSException *e) {
        TGErr(@"[TGProtect] 配置表改写异常: %@", e);
    }
    return result;
}

static void tg_set_err(const char *fmt, const char *arg) {
    snprintf(gConfigErr, sizeof(gConfigErr), fmt, arg ? arg : "?");
}

static void tg_install_config_hook(void) {
    void *dm = dlopen("/System/Library/PrivateFrameworks/DeviceMonitor.framework/DeviceMonitor",
                      RTLD_NOW | RTLD_GLOBAL);
    if (!dm) {
        const char *e = dlerror();
        tg_set_err("dlopen失败:%s", e);
        TGErr(@"[TGProtect] dlopen DeviceMonitor 失败: %s", e);
        return;
    }
    gConfigDlopenOK = 1;

    void *fn = dlsym(dm, "_getConfigurationFor");
    if (!fn) {
        const char *e = dlerror();
        tg_set_err("dlsym失败:%s", e);
        TGErr(@"[TGProtect] 未找到 _getConfigurationFor");
        return;
    }
    gConfigDlsymOK = 1;
    MSHookFunction(fn, (void *)tg_rep_getConfigurationFor, (void **)&orig_getConfigurationFor);
    gConfigHookInstalled = 1;
    gHookCount++;
    TGInfo(@"[TGProtect] _getConfigurationFor hook 已安装");
}

static void tg_install_iokit_hooks(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!iokit) {
        TGErr(@"[TGProtect] dlopen IOKit 失败");
        return;
    }
    void *setProp = dlsym(iokit, "IOServiceSetProperty");
    if (setProp) {
        MSHookFunction(setProp, (void *)tg_rep_IOServiceSetProperty, (void **)&orig_IOServiceSetProperty);
        gHookCount++;
        TGInfo(@"[TGProtect] IOServiceSetProperty hook 已安装");
    } else {
        TGErr(@"[TGProtect] 未找到 IOServiceSetProperty");
    }
    MSHookFunction((void *)IOServiceOpen, (void *)tg_rep_IOServiceOpen, (void **)&orig_IOServiceOpen);
    MSHookFunction((void *)IOConnectCallMethod, (void *)tg_rep_IOConnectCallMethod, (void **)&orig_IOConnectCallMethod);
    gHookCount += 2;
    TGInfo(@"[TGProtect] IOServiceOpen / IOConnectCallMethod hook 已安装");
}

#pragma mark - 安装

void TGProtectInstall(void) {
    if (gInstalled) return;
    gInstalled = YES;

    Class commonProduct = objc_getClass("CommonProduct");
    if (commonProduct) {
        tg_hook(commonProduct, @selector(tryTakeAction), (IMP)tg_rep_tryTakeAction, (IMP *)&orig_tryTakeAction);
        tg_hook(commonProduct, @selector(simulateLightThermalPressure),
                (IMP)tg_rep_simulateLightThermalPressure, (IMP *)&orig_simulateLightThermalPressure);
        tg_hook(commonProduct, @selector(updatePowerzoneTelemetry),
                (IMP)tg_rep_updatePowerzoneTelemetry, (IMP *)&orig_updatePowerzoneTelemetry);
        tg_hook(commonProduct, @selector(setThermalState:), (IMP)tg_rep_setThermalState, (IMP *)&orig_setThermalState);
        tg_hook(commonProduct, @selector(putDeviceInThermalSimulationMode:),
                (IMP)tg_rep_putDeviceInThermalSimulationMode, (IMP *)&orig_putDeviceInThermalSimulationMode);
    } else {
        TGErr(@"[TGProtect] 未找到 CommonProduct");
    }

    Class thermalManager = objc_getClass("ThermalManager");
    if (thermalManager) {
        tg_hook(thermalManager, @selector(evaluateDecisionTree),
                (IMP)tg_rep_evaluateDecisionTree, (IMP *)&orig_evaluateDecisionTree);
        tg_hook(thermalManager, @selector(updateThermalNotification:),
                (IMP)tg_rep_tm_updateThermalNotification, (IMP *)&orig_tm_updateThermalNotification);
        tg_hook(thermalManager, @selector(getReleaseRateForComponent:),
                (IMP)tg_rep_getReleaseRateForComponent, (IMP *)&orig_getReleaseRateForComponent);
        tg_hook(thermalManager, @selector(getBatteryServiceSuggestion:),
                (IMP)tg_rep_getBatteryServiceSuggestion, (IMP *)&orig_getBatteryServiceSuggestion);
    }

    // iOS 16.5 上热压力通知的实际承载类
    Class notificationManager = objc_getClass("NotificationManager");
    if (notificationManager) {
        tg_hook(notificationManager, @selector(updateThermalNotification:),
                (IMP)tg_rep_nm_updateThermalNotification, (IMP *)&orig_nm_updateThermalNotification);
    }

    Class thermalControl = objc_getClass("ThermalControl");
    if (thermalControl) {
        tg_hook(thermalControl, @selector(powerSaveActive), (IMP)tg_rep_tc_powerSaveActive, (IMP *)&orig_tc_powerSaveActive);
        tg_hook(thermalControl, @selector(setPowerSaveActive:), (IMP)tg_rep_tc_setPowerSaveActive, (IMP *)&orig_tc_setPowerSaveActive);
        tg_hook(thermalControl, @selector(setPowerSaveToken:), (IMP)tg_rep_tc_setPowerSaveToken, (IMP *)&orig_tc_setPowerSaveToken);
        tg_hook(thermalControl, @selector(calculateControlEffort:trigger:),
                (IMP)tg_rep_calculateControlEffort, (IMP *)&orig_calculateControlEffort);
        tg_hook(thermalControl, @selector(actionComponentControl),
                (IMP)tg_rep_actionComponentControl, (IMP *)&orig_actionComponentControl);
        tg_hook(thermalControl, @selector(readReleaseRateForAllComponents),
                (IMP)tg_rep_readReleaseRateForAllComponents, (IMP *)&orig_readReleaseRateForAllComponents);
        tg_hook(thermalControl, @selector(initForFastLoop:noDisplay:powerSaveParams:powerZoneParams:),
                (IMP)tg_rep_tc_initForFastLoop, (IMP *)&orig_tc_initForFastLoop);
        tg_hook(thermalControl, @selector(initWithParams:),
                (IMP)tg_rep_tc_initWithParams, (IMP *)&orig_tc_initWithParams);
    }

    Class ppm = objc_getClass("ApplePPMCPU");
    if (ppm) {
        tg_hook(ppm, @selector(setCPULevel:), (IMP)tg_rep_setCPULevel, (IMP *)&orig_setCPULevel);
        tg_hook(ppm, @selector(updateCPU), (IMP)tg_rep_ppm_updateCPU, (IMP *)&orig_ppm_updateCPU);
    }

    Class mitigation = objc_getClass("MitigationController");
    if (mitigation) {
        tg_hook(mitigation, @selector(setMaxCPUPowerTarget:useLegacyPath:setProperty:),
                (IMP)tg_rep_setMaxCPUPowerTarget, (IMP *)&orig_setMaxCPUPowerTarget);
        tg_hook(mitigation, @selector(setCPULowPowerTarget:),
                (IMP)tg_rep_setCPULowPowerTarget, (IMP *)&orig_setCPULowPowerTarget);
        tg_hook(mitigation, @selector(setCPUPowerCeiling:fromDecisionSource:),
                (IMP)tg_rep_setCPUPowerCeiling, (IMP *)&orig_setCPUPowerCeiling);
        tg_hook(mitigation, @selector(setCPUPowerFloor:fromDecisionSource:),
                (IMP)tg_rep_setCPUPowerFloor, (IMP *)&orig_setCPUPowerFloor);
        tg_hook(mitigation, @selector(setCPUPowerZoneTarget:),
                (IMP)tg_rep_setCPUPowerZoneTarget, (IMP *)&orig_setCPUPowerZoneTarget);
        tg_hook(mitigation, @selector(setPackageLowPowerTarget),
                (IMP)tg_rep_setPackageLowPowerTarget, (IMP *)&orig_setPackageLowPowerTarget);
        tg_hook(mitigation, @selector(updateCPU), (IMP)tg_rep_mc_updateCPU, (IMP *)&orig_mc_updateCPU);
        tg_hook(mitigation, @selector(updateGPU), (IMP)tg_rep_mc_updateGPU, (IMP *)&orig_mc_updateGPU);
        tg_hook(mitigation, @selector(updatePackage), (IMP)tg_rep_mc_updatePackage, (IMP *)&orig_mc_updatePackage);
        tg_hook(mitigation, @selector(setCPMSMitigationsEnabled:),
                (IMP)tg_rep_setCPMSMitigationsEnabled, (IMP *)&orig_setCPMSMitigationsEnabled);
    } else {
        TGErr(@"[TGProtect] 未找到 MitigationController");
    }

    tg_install_iokit_hooks();
    tg_install_brightness_hooks();
    tg_install_config_hook();

    TGInfo(@"[TGProtect] 就绪：%d 个钩子，阀门 %.0f°C(原始 %llu)",
           gHookCount, (double)kTGValveRaw / 1000.0, (unsigned long long)kTGValveRaw);
}

#pragma mark - 钩子自检（证明钩子是否真的活着）

// 状态里的拦截计数一直是 0，可能是「系统不走这条路」，也可能是
// 「MSHookFunction 根本没挂上」。两者从计数上看完全一样，必须主动验证。
//
// 关键：不能调 orig_IORegistryEntrySetCFProperty —— 那是原始函数指针，
// 它本来就绕过钩子，调它永远不会计数。必须调**公开符号**本身，
// 这样才经过 MSHookFunction 打过补丁的入口。
static volatile int32_t gSelfTestIOKit  = -1;   // -1=未跑 0=没挂上 1=活着
static volatile int32_t gSelfTestObjC   = -1;
static volatile int32_t gSelfTestOrigOK = -1;   // 原始指针是否拿到了

static void tg_hook_selftest(void) {
    if (gSelfTestIOKit >= 0) return;
    gSelfTestRunning = 1;          // 打开后，钩子不再把自检流量记进真实计数

    gSelfTestOrigOK = (orig_IORegistryEntrySetCFProperty != NULL) ? 1 : 0;

    // ① IOKit 层：调公开符号，键名故意含 brightness 以命中过滤表。
    //    service 传 0（无效句柄），即使钩子失效也只会返回错误，不会改硬件。
    int32_t before = gSelfTestHits;
    (void)IORegistryEntrySetCFProperty(0, CFSTR("tg_selftest_brightness"), kCFBooleanTrue);
    gSelfTestIOKit = (gSelfTestHits > before) ? 1 : 0;

    // ② ObjC 层：真的建一个 BrightnessSystemClient 调一次 setProperty:forKey:。
    //    键名是个从未被写过的私有名，真写下去也不会影响任何东西。
    before = gSelfTestHits;
    @try {
        Class bs = objc_getClass("BrightnessSystemClient");
        if (bs && orig_bs_setProperty_forKey) {
            id client = [[bs alloc] init];
            SEL sel = NSSelectorFromString(@"setProperty:forKey:");
            if (client && [client respondsToSelector:sel]) {
                BOOL (*fn)(id, SEL, id, id) = (BOOL (*)(id, SEL, id, id))objc_msgSend;
                (void)fn(client, sel, @(1), @"tg_selftest_brightness");
            }
        }
    } @catch (NSException *e) {
        TGErr(@"[TGProtect] 自检异常: %@", e);
    }
    gSelfTestObjC = (gSelfTestHits > before) ? 1 : 0;

    gSelfTestRunning = 0;          // 关掉，之后所有流量都算真实
    TGInfo(@"[TGProtect] 钩子自检: IOKit=%d ObjC=%d orig=%d",
           gSelfTestIOKit, gSelfTestObjC, gSelfTestOrigOK);
}

void TGProtectHookSelfTest(void) { tg_hook_selftest(); }
int32_t TGProtectHookSelfTestResult(void) { return gSelfTestIOKit; }

#pragma mark - 诊断

NSDictionary<NSString *, id> *TGProtectStats(void) {
    double c = TGProtectTemperatureC();
    return @{
        @"throttleBlocks": @(gHitThrottle),
        @"dimBlocks":      @(gHitDim),
        @"notifBlocks":    @(gHitNotif),
        @"iokitSeen":      @(gSeenIOKit),
        @"iokitBlocked":   @(gHitIOKit),
        @"connectBlocked": @(gHitConnect),
        @"thermalStateRaw":     @(gStateSeen),
        @"thermalStateApplied": @(gStateApplied),
        @"notifSeen":      @(gNotifSeen),
        @"notifApplied":   @(gNotifApplied),
        @"hookCount":      @(gHookCount),
        @"hookSelfTestIOKit": @(gSelfTestIOKit),
        @"hookSelfTestObjC":  @(gSelfTestObjC),
        @"hookSelfTestOrig":  @(gSelfTestOrigOK),
        @"configHook":        @(gConfigHookInstalled),
        @"configDlopen":      @(gConfigDlopenOK),
        @"configDlsym":       @(gConfigDlsymOK),
        @"configErr":         [NSString stringWithUTF8String:gConfigErr] ?: @"",
        @"configPatchCalls":  @(gConfigPatchCalls),
        @"configPatchValues": @(gConfigPatchValues),
        @"tempC":          @(c == TG_TEMP_UNKNOWN ? -999.0 : c),
        @"valveOpen":      @(TGProtectSafetyValveOpen()),
    };
}
