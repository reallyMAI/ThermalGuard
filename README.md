# ThermalGuard

iOS 越狱温控 + 充电功率管家。Theos + Logos，纯 ObjC（曲线核心是纯 C），
只注入 `thermalmonitord` 一个进程。

## 用它之前先明白一件事

**每个功能开关都是独立的。** 想开哪个就拨哪个，不需要先开「批量开关」。
以前的设计里开关是串联的（拨了防暗屏还得同时开总开关、防降频还得看模式），
看起来像坏的 —— 1.0.49 起已经拆掉了。

| 你拨的开关 | 立刻生效的东西 | 不需要同时开 |
|---|---|---|
| 关闭温度降频 | CPU 不再因发热降频 | 总开关、模式 |
| 屏幕不因发热变暗 | 屏幕不被压低最大亮度 | 总开关 |
| 充电曲线 | 插电时按电池温度压充电功率 | 总开关、模式 |
| 屏蔽粘贴横幅 | 系统「粘贴自 xxx」横幅不弹 | 总开关 |
| 启用记录 | 开始记温度/功率样本 | 总开关 |

「批量开关」只是省事用的斜杠键：拨一次把所有功能一起开关，
但它不是使能前提。

## 功能清单

| # | 开关名（面板原文） | 做什么 | 代价 |
|---|---|---|---|
| ① | 关闭温度降频 | 拦温控决策树 + 钳 CPU 上限，系统不因发热降频 | 同负载下机身更热、更耗电 |
| ② | 屏幕不因发热变暗 | 拦 CoreBrightness 的背光上限写入，屏幕不被压暗 | 高温下屏幕更耗电，发热略增 |
| ③ | 充电曲线 | 电池温度升高 → 线性压低充电功率，27W → 15W 地板 | 高温时充电变慢 |
| ④ | 启用记录 | 环形缓冲记录温度/功率，可看走势、导 CSV | 只读，不影响性能 |
| — | 屏蔽粘贴横幅 | 系统「粘贴自 xxx」横幅不弹 | 无 |

保护分两层，别混：

| | 安全阀 | 保护开关 |
|---|---|---|
| 语义 | 瞬时：超温这一秒放行 | 锁存：跳闸后保持断开 |
| 恢复 | 温度回落自动接管 | 温度类自动（带回差）；写失败/手动不能 |
| 默认温度 | 68°C（SoC 结温） | 72°C（SoC）/ 45°C（电池） |

详见 [docs/05-保护开关设计.md](docs/05-保护开关设计.md) 与
[docs/06-手动档位与记录.md](docs/06-手动档位与记录.md)。

## 第三个功能是重点

充电瓦数 = 输入电压 × 输入电流。电流上限是充电 IC 的可写属性，压下去瓦数
就下来。困难不在"能不能"，而在三件事：

1. **不同机型暴露的属性不同** → 四级执行梯子 L1→L4，运行期探测
2. **写进去不等于生效** → 每次写完立即回读，失败立刻回滚
3. **温度会抖** → EMA + 死区 + 双向斜率限制

曲线（默认值）：

```
≤30°C   27W      34°C  23.3W     38°C  19.6W     42°C  15.9W
32°C   25.2W     36°C  21.5W     40°C  17.8W    ≥43°C  15W
```

`15W` 是写死在代码里的下限，配置改不到 —— 低于它会出现边充边掉电。

原理详见 [docs/02-充电功率原理.md](docs/02-充电功率原理.md)。

## 目录

```
Makefile                      theos 主构建
ThermalGuard.plist            注入过滤：只进 thermalmonitord
entitlements.plist            platform-application + no-sandbox
layout/DEBIAN/
  control                     包元信息
  postinst                    装完 killall thermalmonitord + 写默认偏好
layout/Library/PreferenceLoader/Preferences/ThermalGuardPrefs.plist
src/
  Tweak.x                     ★ 主体：hooks + 主循环 + 状态文件
  TGCurve.{h,c}               ★ 曲线核心（纯 C，无 Foundation，可单测）
  TGCharger.{h,m}             ★ 充电执行梯子 L1–L4 + 回读验证 + 回滚
  TGSafetyCore.{h,c}          ★ 保护开关判定核心（纯 C，可单测）
  TGSafety.{h,m}              保护开关的 ObjC 包装
  TGHistoryCore.{h,c}         ★ 记录核心：环形缓冲 + 零花线（纯 C，可单测）
  TGHistory.{h,m}             记录的 ObjC 包装 + 落盘 + CSV
  TGSafeBoot.{h,c}            ★ 崩溃循环自保护（纯 C，可单测）—— thermalmonitord 反复崩会自禁用
  TGSensor.{h,m}              温度 / 充电态 / 实际瓦数回读
  TGConfig.{h,m}              偏好装载、机型表、手动档位、功能组合判定
  TGCompat.{h,m}              libroot 运行期 dlopen（roothide 裸名优先）
  TGHooks.h                   DeviceMonitor 私有接口声明
  TGLog.h                     日志
prefs/                        设置面板（PSListController）
tests/
  test_curve.c                曲线测试（515 条断言）
  test_guard.c                保护开关测试（42 条断言）
  test_history.c              记录核心测试（46 条断言）
  test_safeboot.c             崩溃循环保护测试（38 条断言）
  test_curve_mirror.py        Python 镜像实现（无编译器时的交叉验证）
docs/
  01-逆向依据.md              CPU Free / insulation 的实证对照
  02-充电功率原理.md          ★ 为什么能降、怎么降、边界在哪
  03-真机验证.md              逐项验证清单与判定标准
  04-编译与安装.md            CI / WSL / macOS 三条路
  05-保护开关设计.md          ★ 两层保护的语义分工
  06-手动档位与记录.md        ★ 手动充电档位 + 温控记录的形式与存储
  07-单机测试安全指南.md      ★ roothide / iOS 16.5.1 单机测试顺序与救援
.github/workflows/build.yml   云端出包 + 四个 host-tests
```

## 快速开始

```bash
# 1) 本机验证曲线算法（无需 iOS 环境）
python tests/test_curve_mirror.py

# 2) 出包：推到 GitHub 后 Actions 里 Run workflow
# 3) 装机
scp -P 2222 packages/*.deb root@<ip>:/tmp/
ssh -P 2222 root@<ip> 'dpkg -i /tmp/com.noct.thermalguard_*.deb'
ssh -P 2222 root@<ip> 'killall thermalmonitord'
```

装完默认全部功能关闭，去设置里逐项打开（每项都独立，不用开总开关）。

装完怎么确认它真的在跑：

```bash
# 1) 状态文件必须在刷新（每 2 秒一次，年龄应 < 10 秒）
ssh root@<ip> 'python3 -c "
import plistlib,time
d=plistlib.load(open(\"/var/mobile/Library/Preferences/com.noct.thermalguard.status.plist\",\"rb\"))
print(d[\"version\"], round(time.time()-d[\"updated\"]/1000,1))
"'

# 2) 三个功能是否各自生效（应该只由对应开关决定，与 enabled 无关）
#    throttleActive <- antiThrottle
#    antiDim        <- antiDim
#    curveActive    <- chargeCurve

# 3) 防暗屏是否真的在拦（>0 才算在干活）
#    bkWriteSeen / bkWriteBlock
```

**状态文件不刷新**先查崩溃循环计数 —— 180 秒内重启 4 次插件会自禁用：

```bash
ssh root@<ip> 'rm -f /var/mobile/Library/Preferences/com.noct.thermalguard.boot.plist'
ssh root@<ip> 'killall thermalmonitord'
```

## 设计取舍

**只注入 thermalmonitord** —— 它持有 `CommonProduct` 和 `MitigationController`
的实例，两个参考项目都是这个落点。不注入 SpringBoard，所以没有控制中心模块。

**不做配置表全套改写** —— CPU Free 改 `thermalThresholds` /
`dieTemperatureThresholds` 等一堆阈值；本项目只动背光数组（防暗屏需要），
其余走 hook 拦截。改配置文件是"改数据"，hook 是"改行为"，后者更容易在
iOS 升级后存活，也更容易回滚。

**开关默认全关** —— 装完不吃惊。用户开哪个才管哪个，且互不牵连：
只开防暗屏不会顺带得到防降频。

**曲线是纯 C** —— 算法能脱离 iOS 环境验证。CI 每次编译真 C 代码跑断言，
不是"看起来对"。

**不做假设，全部探测** —— 充电属性在不同机型/iOS 版本上可写性不同。
探测不到就退到 L4（软件降功耗），状态面板如实显示"执行层 L4"，
不假装限流成功。

## 已知边界

- 控制中心模块未做（CPU Free 有）
- A18/A19 的峰值充电瓦数是推断值，需要真机校准
- 无线充电不暴露限流属性 → 自动退到 L4
- 80% 后的涓流、极低温禁充、极高温停充都是硬件/内核层行为，不干预
- `InputCurrentLimit` 能否写取决于充电 IC 型号；写不进时降级到 L4（降 CPU 功耗）
- 单机测试前先读 [docs/07-单机测试安全指南.md](docs/07-单机测试安全指南.md)

## 崩溃循环保护

注入的是 `thermalmonitord` —— iOS 的温控守护进程。%ctor 崩了 launchd 会立刻
重拉再崩，形成崩溃循环，整机温控与电池上报全丢。

`TGSafeBoot` 在 %ctor 第一行做判定：3 分钟内启动超过 4 次就本次不装任何 hook。
恢复只需删除 `/var/mobile/Library/Preferences/com.noct.thermalguard.boot.plist`，
或直接 `dpkg -r com.noct.thermalguard`。`postinst` 每次安装会自动清计数。

## 授权

GPL-3.0（继承 insulation 的许可，见 LICENSE）。
