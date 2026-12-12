//
//  TGConfig.h —— 偏好装载
//
//  三个功能各自独立开关，全部默认关闭，装完不吃惊：
//    1) antiThrottle    防降频
//    2) antiDim         防温控暗屏
//    3) 安全阀          瞬时超温即交还系统
//
//  充电功率曲线（按温度降充电功率）已移除：
//   iOS 16.5 的充电 IC 不接受用户态写入，执行层永远退到 L4，
//   任何档位都不会改变实际充电电流 —— 留着只会误导。
//
#ifndef TG_CONFIG_H
#define TG_CONFIG_H
#import <Foundation/Foundation.h>

#define TG_DOMAIN        @"com.noct.thermalguard"
#define TG_NOTIFY_RELOAD CFSTR("com.noct.thermalguard/settingsChanged")
#define TG_NOTIFY_MODE   CFSTR("com.noct.thermalguard/modeChanged")

@interface TGConfig : NSObject
+ (instancetype)shared;

// 每个功能开关自己说了算：throttleActive/dimActive 只受对应开关影响。
// 总开关（批量开关）已在 1.0.50 移除——面板上每个开关就是最终状态。
// anyFeatureActive = 两个里任意一个开着（给状态展示用）。
@property (atomic, readonly) BOOL     anyFeatureActive;

// 1) 防降频 / 2) 防暗屏
@property (atomic, readonly) BOOL     antiThrottle;
@property (atomic, readonly) BOOL     antiDim;

// 3) 温控记录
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
@property (atomic, readonly) NSString *modelName;

- (void)reload;

// 组合判定：Tweak.x 只管调这些
- (BOOL)throttleActive;   // 防降频是否该生效
- (BOOL)dimActive;        // 防暗屏是否该生效
@end

#endif
