//
//  TGHooks.h —— DeviceMonitor / IOKit 私有接口声明
//
//  签名从系统二进制的 __objc_methname 字符串表核对得出。
//
//  iOS 大版本升级后 selector 若变化，这里就是唯一需要改的地方。
//
#ifndef TG_HOOKS_H
#define TG_HOOKS_H
#import <Foundation/Foundation.h>

#pragma mark - CommonProduct (DeviceMonitor.framework)

@interface TGCommonProduct : NSObject
- (int)arcVirtualTemperature;
- (int)arcModuleTemperature;
- (int)gasGaugeBatteryTemperature;
- (int)getFrontDisplayCenterTemperature;
- (void)writeAllCornerTemperatures:(int)v;
- (id)initProduct:(id)params;
- (void)putDeviceInThermalSimulationMode:(id)level;
- (void)putDeviceInLowTempSimulationMode:(id)level;
- (int)maxControlEffort;
- (int64_t)thermalPressureLevel;
- (void)setThermalState:(int)state;
- (void)tryTakeAction;
- (void)handleMCSThermalPressure;
- (void)simulateLightThermalPressure;
- (void)updatePowerzoneTelemetry;
- (void)calculateControlEffort:(id)a trigger:(id)b;
@end

#pragma mark - MitigationController (DeviceMonitor.framework)

@interface TGMitigationController : NSObject
- (id)initForFastLoop:(BOOL)fast noDisplay:(BOOL)noDisp
      powerSaveParams:(id)ps powerZoneParams:(id)pz;
- (int)CPULevel;
- (int)CPUPower;
- (int)GPUPower;
- (int)getCurrentCPUPower;
- (int)getCPUTargetPower;
- (int)getPackageTargetPower;
- (BOOL)powerSaveActive;
- (void)setCPULevel:(int)v;
- (void)setCPUPowerCeiling:(int)v fromDecisionSource:(int)src;
- (void)setCPUPowerFloor:(int)v fromDecisionSource:(int)src;
- (void)setGPUPowerCeiling:(int)v fromDecisionSource:(int)src;
- (void)setGPUPowerZoneTarget:(int)v;
- (void)setCPUPowerZoneTarget:(int)v;
- (void)setCPULowPowerTarget:(int)v;
- (void)setPackagePowerCeiling:(int)v fromDecisionSource:(int)src;
- (void)setPackageLowPowerTarget;
- (void)setCPMSMitigationsEnabled:(BOOL)v;
- (void)setMaxCPUPowerTarget:(int)v useLegacyPath:(BOOL)legacy setProperty:(id)prop;
- (void)setPowerSaveActive:(BOOL)v;
- (void)setPowerSaveToken:(int)v;
- (void)updateCPU;
- (void)updateGPU;
- (void)updatePackage;
- (void)evaluateDecisionTree;
- (void)suppressThermalNotifications;
- (void)updateThermalNotification:(id)a;
@end


#pragma mark - ThermalManager

@interface TGThermalManager : NSObject
- (void)evaluateDecisionTree;
- (void)updateThermalNotification:(id)note;
- (float)getReleaseRateForComponent:(id)component;
- (id)getBatteryServiceSuggestion:(id)arg;
@end

#pragma mark - NotificationManager（iOS 16.5 承载热压力通知）

@interface TGNotificationManager : NSObject
- (void)updateThermalNotification:(unsigned long long)level;
@end

#pragma mark - ThermalControl

@interface TGThermalControl : NSObject
- (id)initForFastLoop:(BOOL)fast noDisplay:(BOOL)noDisp
      powerSaveParams:(id)ps powerZoneParams:(id)pz;
- (id)initWithParams:(id)params;
- (BOOL)powerSaveActive;
- (void)setPowerSaveActive:(BOOL)v;
- (void)setPowerSaveToken:(id)token;
- (float)calculateControlEffort:(id)component trigger:(id)trigger;
- (void)actionComponentControl;
- (void)readReleaseRateForAllComponents;
@end

#pragma mark - ApplePPMCPU

@interface TGApplePPMCPU : NSObject
- (void)setCPULevel:(int)level;
- (void)updateCPU;
@end

#endif
