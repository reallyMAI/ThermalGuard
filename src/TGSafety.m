//
//  TGSafety.m —— 保护开关的 ObjC 包装
//
#import "TGSafety.h"
#import "TGConfig.h"
#import "TGLog.h"
#import <os/lock.h>
#include <string.h>

@interface TGSafety ()
@property (atomic, readwrite) NSInteger tripCountCache;
@end

@implementation TGSafety {
    TGGuardState  _state;
    TGGuardParams _params;
    os_unfair_lock _lock;
    BOOL _lastTripped;
}

+ (instancetype)shared {
    static TGSafety *inst;
    static dispatch_once_t tok;
    dispatch_once(&tok, ^{ inst = [[TGSafety alloc] init]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = OS_UNFAIR_LOCK_INIT;
        TGGuardReset(&_state);
        _lastTripped = NO;
        [self refreshParams];
    }
    return self;
}

- (void)refreshParams {
    TGConfig *c = TGConfig.shared;
    TGGuardParams p = {
        .socLimitC       = c.guardSocC,
        .batLimitC       = c.guardBatteryC,
        .failThreshold   = (int)c.guardFailCount,
        .sensorThreshold = (int)c.guardMissCount,
        .hysteresisC     = c.guardHysteresisC,
        .autoRecover     = c.guardAutoRecover,
    };
    TGGuardSanitize(&p);
    os_unfair_lock_lock(&_lock);
    _params = p;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)tickWithSocC:(double)socC batteryC:(double)batC socValid:(BOOL)socValid {
    TGConfig *c = TGConfig.shared;

    // 总开关关掉 = 不启用这层保护，放行接管（不再假装"已跳闸"）
    if (!c.guardEnabled) {
        os_unfair_lock_lock(&_lock);
        BOOL was = _lastTripped;
        _lastTripped = NO;
        os_unfair_lock_unlock(&_lock);
        if (was) TGInfo(@"保护开关已关闭 → 不再拦截");
        return NO;
    }

    [self refreshParams];

    // 设置面板的「立即恢复系统控制」是一个一次性请求
    if (c.guardClearRequest) {
        TGInfo(@"收到手动恢复请求 → 清除跳闸原因");
        [self clearAllReasons];
        // 必须消费掉请求位，否则每次 reload 都会重复清除，保护开关永不生效
        [c clearGuardRequestFlag];
    }

    os_unfair_lock_lock(&_lock);
    TGGuardReportSensor(&_state, &_params, socC, batC, socValid ? true : false);
    TGGuardAutoRecover(&_state, &_params, socC, batC, socValid ? true : false);
    BOOL tripped = TGGuardTripped(&_state);
    uint32_t reasons = _state.reasons;
    BOOL changed = (tripped != _lastTripped);
    _lastTripped = tripped;
    _tripCountCache = _state.tripCount;
    os_unfair_lock_unlock(&_lock);

    if (changed) {
        if (tripped) {
            TGInfo(@"保护开关跳闸：%s（SoC %.1f°C / 电池 %.1f°C）→ 交还系统控制",
                   [self reasonStringForMask:reasons],
                   socValid ? socC : -1.0, batC);
        } else {
            TGInfo(@"保护开关复位 → 恢复接管");
        }
    }
    return tripped;
}

- (void)reportWrite:(BOOL)ok {
    // 保护开关关闭时不再累计写失败：否则这层等于没关，照样跳闸
    if (!TGConfig.shared.guardEnabled) return;

    os_unfair_lock_lock(&_lock);
    TGGuardReportWrite(&_state, &_params, ok ? true : false);
    BOOL tripped = TGGuardTripped(&_state);
    uint32_t reasons = _state.reasons;
    _lastTripped = tripped;
    _tripCountCache = _state.tripCount;
    os_unfair_lock_unlock(&_lock);

    if (!ok) {
        TGLog(@"充电属性写入失败（连续第 %d 次）", _state.consecutiveFailures);
    }
    if (tripped && (reasons & TGGuardWriteFail)) {
        TGInfo(@"写失败达阈值 → 保护开关跳闸（需手动恢复）");
    }
}

- (void)setManualTrip:(BOOL)on {
    os_unfair_lock_lock(&_lock);
    TGGuardSetManual(&_state, on ? true : false);
    _lastTripped = TGGuardTripped(&_state);
    os_unfair_lock_unlock(&_lock);
    TGInfo(@"手动%@", on ? @"交还系统控制" : @"恢复接管");
}

- (BOOL)manualTripped {
    os_unfair_lock_lock(&_lock);
    BOOL v = (_state.reasons & TGGuardManual) != 0;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)clearAllReasons {
    os_unfair_lock_lock(&_lock);
    TGGuardReset(&_state);
    _lastTripped = NO;
    os_unfair_lock_unlock(&_lock);
}

- (uint32_t)reasons {
    os_unfair_lock_lock(&_lock);
    uint32_t v = _state.reasons;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (const char *)reasonStringForMask:(uint32_t)mask {
    if (mask == TGGuardNone) return "正常";
    static __thread char buf[256];
    buf[0] = '\0';
    for (uint32_t r = 1; r <= TGGuardWriteFail; r <<= 1) {
        if (!(mask & r)) continue;
        const char *t = TGGuardReasonText((TGGuardReason)r);
        if (!t) continue;
        if (buf[0]) strlcat(buf, " + ", sizeof(buf));
        strlcat(buf, t, sizeof(buf));
    }
    return buf[0] ? buf : "未知";
}

- (NSArray<NSString *> *)reasonTexts {
    uint32_t mask = [self reasons];
    NSMutableArray *arr = [NSMutableArray array];
    if (mask == TGGuardNone) {
        [arr addObject:@"正常（接管中）"];
        return arr;
    }
    for (uint32_t r = 1; r <= TGGuardWriteFail; r <<= 1) {
        if (!(mask & r)) continue;
        const char *t = TGGuardReasonText((TGGuardReason)r);
        if (t) [arr addObject:[NSString stringWithUTF8String:t]];
    }
    return arr;
}

- (NSInteger)tripCount {
    os_unfair_lock_lock(&_lock);
    NSInteger v = _state.tripCount;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (NSDictionary *)diagnostics {
    os_unfair_lock_lock(&_lock);
    uint32_t mask = _state.reasons;
    int fails = _state.consecutiveFailures;
    int misses = _state.consecutiveSensorMisses;
    NSInteger trips = _state.tripCount;
    os_unfair_lock_unlock(&_lock);

    return @{
        @"guardTripped":  @(mask != TGGuardNone),
        @"guardReason":   [NSString stringWithUTF8String:[self reasonStringForMask:mask]],
        @"guardReasonMask": @(mask),
        @"guardTripCount": @(trips),
        @"guardFails":    @(fails),
        @"guardMisses":   @(misses),
    };
}

@end
