//
//  TGSensor.h —— 温度 / 充电状态 / 充电功率回读
//
//  三条数据来源，全部带兜底：
//    1) 温度   : thermalmonitord 里的 CommonProduct 原始 getter（定点 0.01°C）
//                → 失败时走 IOKit AppleARMPlatform 的 die-tempature
//    2) 充电态 : IOKit AppleSmartBattery 的 ExternalConnected / IsCharging
//    3) 充电瓦数: AppleSmartBattery 的 AdapterDetails（协商后充电器侧瓦数）
//                → 失败时用 Voltage * Amperage / 1e6 估算电池侧输入
//
#ifndef TG_SENSOR_H
#define TG_SENSOR_H
#import <Foundation/Foundation.h>

#define TG_TEMP_UNKNOWN (-999.0)
#define TG_WATT_UNKNOWN (-1.0)

@class TGCommonProduct;

NS_ASSUME_NONNULL_BEGIN

double TGSensorDieTemperature(void);

// 屏幕亮度 0~1（读 IOKit 背光服务，失败返回 -1）
double TGSensorScreenBrightness(void);

NSArray *TGBrightProbe(void);        // SoC 结温 °C
double TGSensorBatteryTemperature(void);    // 电池温度 °C（曲线用这个）
BOOL   TGSensorIsCharging(void);            // 是否正在充电（插电 + 实际进电）
BOOL   TGSensorIsPluggedIn(void);           // 是否插着电源（不看是否在充）

double TGSensorInputWatts(void);            // 当前实际充电瓦数；未知返回 TG_WATT_UNKNOWN
double TGSensorNegotiatedWatts(void);       // 充电器协商瓦数（AdapterDetails.Watts）
double TGSensorAdapterVolts(void);          // 协商电压（V）；未知返回 TG_WATT_UNKNOWN

void   TGSensorAttachCommonProduct(TGCommonProduct *_Nullable obj);
// hook gasGaugeBatteryTemperature 时直写缓存，不能回调上面的 getter（会递归）
void   TGSensorRecordBatteryCelsius(double celsius);

// 安全阀：YES = 立刻把一切交还系统（过热 / 读温失败 / 数据过期）
BOOL   TGSafeValveOpen(void);

NS_ASSUME_NONNULL_END

#endif
