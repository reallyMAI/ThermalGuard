//
//  TGConfig.h —— 偏好装载
//
//  四个功能各自独立开关，全部默认关闭，装完不吃惊：
//    1) antiThrottle    防降频
//    2) antiDim         防温控暗屏
//    3) chargeCurve     充电功率随温度下降（本项目的核心新增）
//    4) chargeCapW      充电功率上限（不含曲线的静态上限）
//
#ifndef TG_CONFIG_H
#define TG_CONFIG_H
#import <Foundation/Foundation.h>

#define TG_DOMAIN        @"com.noct.thermalguard"
#define TG_NOTIFY_RELOAD CFSTR("com.noct.thermalguard/settingsChanged")
#define TG_NOTIFY_MODE   CFSTR("com.noct.thermalguard/modeChanged")

#define TG_CURVE_FLOOR_W       15.0     // 地板 15W：再低对充电速度影响明显
#define TG_CURVE_DEFAULT_START 30.0     // 开始降功率的电池温度
#define TG_CURVE_DEFAULT_STOP  43.0     // 降到底板的电池温度
#define TG_CURVE_DEFAULT_FULL  27.0     // 满速目标（iPhone 实测峰值 27W 档）

typedef NS_ENUM(NSInteger, TGMode) {
    TGModeBalanced = 0,   // 平衡：防降频 + 充电曲线
    TGModeFull     = 1,   // 满血：只防降频，充电全速
    TGModeCharge   = 2,   // 充电优先：只跑充电曲线，不碰性能
};

// 手动充电档位：覆盖温度曲线，直接钉在固定功率
typedef NS_ENUM(NSInteger, TGChargeMode) {
    TGChargeModeAuto     = 0,   // 曲线（按温度自动）
    TGChargeModeFull     = 1,   // 满速：不限制，用充电器能给的最大
    TGChargeModeStandard = 2,   // 标准 20W
    TGChargeModeSlow     = 3,   // 慢充 12W（夜间/发热场景）
    TGChargeModeTrickle  = 4,   // 涓流 7.5W（边用边充不掉电，发热最低）
    TGChargeModePause    = 5,   // 暂停充电（限流到最低，系统会显示未在充电）
};

// 手动档位的目标瓦数；Auto 返回 -1（表示走曲线）
double TGChargeModeWatts(TGChargeMode m);

@interface TGConfig : NSObject
+ (instancetype)shared;

@property (atomic, readonly) BOOL     enabled;
@property (atomic, readonly) TGMode   mode;

// 每个功能开关自己说了算：curveActive/throttleActive/dimActive 只受对应开关影响，
// 不再被 enabled 或 mode 串联。enabled 改成「批量开关」（面板一键全开/全关）。
// anyFeatureActive = 三个里任意一个开着（给状态展示用）。
@property (atomic, readonly) BOOL     anyFeatureActive;

// 1) 防降频 / 2) 防暗屏
@property (atomic, readonly) BOOL     antiThrottle;
@property (atomic, readonly) BOOL     antiDim;

// 3) 充电曲线
@property (atomic, readonly) BOOL     chargeCurve;
@property (atomic, readonly) double   chargeStartC;
@property (atomic, readonly) double   chargeStopC;
@property (atomic, readonly) double   chargeFullW;
@property (atomic, readonly) double   chargeFloorW;
@property (atomic, readonly) double   chargeDeadbandW;
@property (atomic, readonly) double   chargeSlewDownWps;
@property (atomic, readonly) double   chargeSlewUpWps;
@property (atomic, readonly) double   chargeEmaAlpha;

// 4) 静态功率上限（0 = 不限制；曲线运行时取两者较小值）
@property (atomic, readonly) double   chargeCapW;

// 5) 手动充电档位（覆盖温度曲线）
@property (atomic, readonly) TGChargeMode chargeMode;
@property (atomic, readonly) BOOL     chargeModeEnabled;

// 6) 温控记录
@property (atomic, readonly) BOOL     historyEnabled;
@property (atomic, readonly) NSInteger historyInterval;   // 采样间隔（秒）

// 安全阀（瞬时：超温这一瞬间放行，回落立刻接管）
@property (atomic, readonly) BOOL     safeValve;
@property (atomic, readonly) double   safeValveC;

// 保护开关（锁存：跳闸后保持断开，需明确动作恢复）
@property (atomic, readonly) BOOL     guardEnabled;      // 总开关
@property (atomic, readonly) double   guardSocC;         // SoC 结温上限
@property (atomic, readonly) double   guardBatteryC;     // 电池温度上限
@property (atomic, readonly) BOOL     guardAutoRecover;  // 温度类是否允许自动恢复
@property (atomic, readonly) double   guardHysteresisC;  // 自动恢复回差
@property (atomic, readonly) NSInteger guardFailCount;   // 连续写失败多少次跳闸
@property (atomic, readonly) NSInteger guardMissCount;   // 连续读温失败多少次跳闸

// 恢复系统控制（一次性动作，由设置面板置位，dylib 消费后自行复位）
@property (atomic, readonly) BOOL     guardClearRequest;

// 消费掉一次性恢复请求：把偏好里的 guardClearRequest 写回 false
- (void)clearGuardRequestFlag;

// 硬件
@property (atomic, readonly) NSInteger hardwareMaxMHz;
@property (atomic, readonly) double    hardwareMaxChargeW;
@property (atomic, readonly) NSString *modelName;

- (void)reload;

// 组合判定：把「总开关 + 单项开关 + 模式」收敛成一次判断，Tweak.x 只管调这些
- (BOOL)curveActive;      // 充电功率曲线是否该运行
- (BOOL)throttleActive;   // 防降频是否该生效
- (BOOL)dimActive;        // 防暗屏是否该生效
- (BOOL)manualChargeModeActive;   // 手动档位是否该生效
@end

#endif
