//
//  TGCharger.h —— 充电功率执行层（本项目的核心）
//
//  ═══════════════════════════════════════════════════════════════════════
//  为什么能做「随温度降低充电功率」：充电功率 = 输入电压 × 输入电流。
//  USB-PD / BC1.2 的输入电流上限是充电 IC 的可写参数，越狱后可以调低：
//  电流一降，充电器要么切到更低 PDO 档，要么维持电压只出更少电流，
//  两种情况的后果都是瓦数下降。所以这不是"理论可行"，而是可直接实现的。
//
//  执行梯子（运行期逐级探测，探测到的能力写进状态文件供设置面板显示）：
//    L1  AppleSmartBattery  → InputCurrentLimit (mA)   ← 首选，通用性最好
//    L2  AppleSmartBattery  → ChargerData 字典里的
//        ChargingCurrent / InputCurrentLimit (mA)      ← 部分机型只认这里
//    L3  AppleSmartBattery  → AdapterDetails 里压低
//        Current(mA)，迫使重新协商                       ← 老机型兜底
//    L4  降 CPU/GPU 功耗，让机身不去撞系统自己的降流门限  ← 永远可用
//
//  L1–L3 都需要写成功并回读确认；写失败就降到下一级。全部失败时只跑 L4，
//  状态文件里 capability 字段会写明实际生效的是哪一级，绝不假装成功。
//
//  安全约束（这些不是可选项，写死在代码里）：
//    • 目标瓦数下限 15W：低于此值时系统负载可能超过输入，边充边掉电
//    • 保守上限：不超过充电器当前协商瓦数，避免"越限充"
//    • 任何写失败立刻回滚到原值
//    • 断电 / 停充 / 安全阀打开 → 立刻恢复原始限制
//  ═══════════════════════════════════════════════════════════════════════
//
#ifndef TG_CHARGER_H
#define TG_CHARGER_H
#import <Foundation/Foundation.h>
#import "TGCurve.h"

typedef NS_ENUM(NSInteger, TGActuatorLevel) {
    TGActuatorNone    = 0,   // 尚未探测
    TGActuatorBattery = 1,   // L1: InputCurrentLimit
    TGActuatorCharger = 2,   // L2: ChargerData
    TGActuatorAdapter = 3,   // L3: AdapterDetails
    TGActuatorThermal = 4,   // L4: 只剩降 CPU 功耗
};

typedef NS_ENUM(NSInteger, TGChargerResult) {
    TGChargerOK        = 0,
    TGChargerNoService = 1,   // 找不到 AppleSmartBattery
    TGChargerWriteFail = 2,   // 属性写不进去
    TGChargerRollback  = 3,   // 已回滚
    TGChargerNoop      = 4,   // 无变化，未动作
};

@interface TGCharger : NSObject
+ (instancetype)shared;

// 当前生效的执行层（Tweak.x 用它决定是否需要在 L4 用降频代偿）
@property (atomic, readonly) TGActuatorLevel level;
// 上一次成功施加的目标瓦数；0 = 未施加限制
@property (atomic, readonly) double appliedWatts;

// 探测可用的执行层；返回实际能用的最高一级
- (TGActuatorLevel)probe;

// 施加目标瓦数。watts <= 0 表示「撤掉限制，恢复系统默认」。
// 返回值只反映这一次写操作，不表示最终达成——请用 currentWatts 验证。
- (TGChargerResult)applyWatts:(double)watts;

// 同上，但 allowBelowFloor=YES 时允许突破 15W 地板（最低到 2.5W）。
// 只给手动档位（涓流/暂停）用；曲线模式必须走上面那个方法。
- (TGChargerResult)applyWatts:(double)watts allowBelowFloor:(BOOL)allowBelowFloor;

// 撤销全部限制并把原始值写回（卸载 / 关闭开关 / 安全阀 / 断开充电时调用）
- (void)restore;

// 回读
- (double)currentWatts;         // 当前实际输入瓦数（-1 未知）
- (double)negotiatedWatts;      // 充电器协商瓦数（-1 未知）
- (NSInteger)appliedCurrentMA;  // 我们施加的限流值；0 = 未限制

// 诊断词典（写进状态 plist，设置面板直接展示）
- (NSDictionary *)diagnostics;

// 只读诊断：判断「插着电却不充」到底是协商失败还是电池管理停充
- (NSInteger)notChargingReason;   // ChargerData.NotChargingReason（256 = 热限制）
- (NSInteger)usbBusAllocation;    // AppleUSBHostPort 的电流分配（mA）

@end

#endif
