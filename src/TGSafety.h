//
//  TGSafety.h —— 保护开关（锁存式跳闸）
//
//  三层保护的分工，别混：
//
//    ① 安全阀 TGSafeValveOpen()      瞬时：温度超了这一刻放行，回落立刻接管
//    ② 保护开关 TGGuard（本文件）    锁存：跳闸后保持断开，需明确动作恢复
//    ③ 曲线硬地板 15W                永远生效：配置改不到
//
//  保护开关的六个触发源：
//    • SoC 结温     超过 socLimitC
//    • 电池温度     超过 batLimitC（充电时的真正约束）
//    • 读温失败     连续 N 次拿不到温度
//    • 写入失败     连续 N 次写充电属性失败
//    • 手动         用户在设置里点「立即恢复系统控制」
//    • 卸载/关闭    总开关关掉时
//
//  恢复规则（写在 TGSafetyCore.c，有单测）：
//    温度类 → 回落到「上限 − 回差」以下可自动恢复
//    手动 / 写入失败 → 只能手动清除，绝不自动恢复
//
#ifndef TG_SAFETY_H
#define TG_SAFETY_H
#import <Foundation/Foundation.h>
#import "TGSafetyCore.h"

@interface TGSafety : NSObject
+ (instancetype)shared;

// 每次主循环调用：喂温度 + 写操作结果 + 执行自动恢复
// 返回 YES 表示当前处于跳闸状态（调用方应立刻 restore 并停止接管）
- (BOOL)tickWithSocC:(double)socC batteryC:(double)batC socValid:(BOOL)socValid;

// 上报一次充电属性写结果（成功/失败）
- (void)reportWrite:(BOOL)ok;

// 手动跳闸 / 解除
- (void)setManualTrip:(BOOL)on;
- (BOOL)manualTripped;

// 清除全部跳闸原因（只对可清除的部分生效；写失败类需要显式清）
- (void)clearAllReasons;

// 诊断
- (uint32_t)reasons;
- (NSArray<NSString *> *)reasonTexts;   // 中文描述数组
- (NSInteger)tripCount;
- (NSDictionary *)diagnostics;

@end

#endif
