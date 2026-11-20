//
//  TGHooks.h —— DeviceMonitor / IOKit 私有接口声明
//
//  来源：be-huge/insulation 的 insulationC/include/Power_header/*.h（GPL-3.0），
//  并用 CPU Free 5.2.0 的 __objc_methname 字符串表交叉验证签名
//  （证据见 docs/01-逆向依据.md）。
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

#pragma mark - HidSensors

@interface TGHidSensors : NSObject
- (void)handleTemperatureEvent:(int)code service:(id)svc;
@end

#pragma mark - CPMSHelper

@interface TGCPMSHelper : NSObject
+ (id)sharedInstance;
- (unsigned)getMaxPowerForComponent:(int)comp;
- (unsigned)getMinPowerForComponent:(int)comp;
- (int)readReleaseRateForAllComponents;
- (id)getReleaseRateForComponent:(id)comp;
- (id)getBatteryServiceSuggestion:(id)a;
@end

#endif
