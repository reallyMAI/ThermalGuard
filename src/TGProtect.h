//
//  TGProtect.h —— 三件套执行层
//
//  本模块承担 ThermalGuard 的三个核心功能：
//
//    ① CPU 防降频     tg_throttle  → 决策树 / MitigationController / ApplePPMCPU
//    ② 屏幕防降亮度   tg_dim       → IOKit 属性写入（brightness/backlight/displaystatus）
//    ③ 70°C 安全阀    本模块内建    → 原始温度 > 69999（≈70.0°C）时整层放行
//
//  判定方式：「决策树整层拦断 + IOKit 属性写入过滤」，
//  安全阀用原始传感器读数，比 die 温度更快也更贴近硬件。
//
#ifndef TG_PROTECT_H
#define TG_PROTECT_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// 安装全部钩子（%ctor 里调用一次）。可重复调用，内部只装一次。
void TGProtectInstall(void);

// 设置变更后调用：刷新内部缓存（开关值本身实时从 TGConfig 读，这里只清温度缓存）

// 安全阀：YES = 此刻交还系统（温度超阈值 / 读温失败 / 阀门被关掉以外的兜底）
BOOL TGProtectSafetyValveOpen(void);

// YES = 放行系统原实现（此刻不做任何干预）
BOOL TGProtectAllowsSystem(void);

// 当前温度（°C）；未知返回 TG_TEMP_UNKNOWN（-999）
double TGProtectTemperatureC(void);

// 诊断计数（写进状态文件，供设置面板展示）
NSDictionary<NSString *, id> *TGProtectStats(void);

// 钩子自检：主动调用一次被 hook 的入口，验证拦截层是否真的生效。
// 返回 1=活着 0=没挂上 -1=还没跑
void    TGProtectHookSelfTest(void);
int32_t TGProtectHookSelfTestResult(void);

NS_ASSUME_NONNULL_END

#endif
