# ThermalGuard

iOS 越狱温控管家。Theos + Logos，纯 ObjC（防护判定核心是纯 C，可脱离 iOS 单测），
**只注入 `thermalmonitord` 一个进程**。

面向 roothide / rootless / 传统 rootful 三套环境，已在 **iPhone 14 Pro / iOS 16.5.1
（roothide + ElleKit）** 实机验证。

## 用它之前先明白一件事

**每个功能开关都是独立的。** 想开哪个就拨哪个，没有「总开关」，也不需要先开别的。

| 你拨的开关 | 立刻生效的东西 | 不需要同时开 |
|---|---|---|
| 关闭温度降频 | CPU 不再因发热降频 | 任何别的开关 |
| 屏幕不因发热变暗 | 屏幕不被压低最大亮度 | 任何别的开关 |
| 屏蔽粘贴横幅 | 系统「粘贴自 xxx」横幅不弹 | 任何别的开关 |
| 启用记录 | 开始记温度/亮度样本 | 任何别的开关 |

（早期版本有「批量开关」，1.0.49 起已拆掉；现在面板上每一项都是平权的。）

## 功能清单

| # | 开关名（面板原文） | 做什么 | 代价 |
|---|---|---|---|
| ① | 关闭温度降频 | 拦温控决策树 + 钳 CPU 上限，系统不因发热降频 | 同负载下机身更热、更耗电 |
| ② | 屏幕不因发热变暗 | 拦 CoreBrightness 的背光上限写入，屏幕不被压暗 | 高温下屏幕更耗电，发热略增 |
| ③ | 屏蔽粘贴横幅 | 拦 SpringBoard 的顶部横幅 | 无 |
| ④ | 启用记录 | 环形缓冲记录温度/亮度，可看走势、导 CSV | 只读，不影响性能 |

所有开关**默认关闭**，装完不吃惊。

## 两层保护，别混

| | 安全阀 | 保护开关 |
|---|---|---|
| 语义 | 瞬时：超温这一秒放行 | 锁存：跳闸后保持断开 |
| 恢复 | 温度回落自动接管 | 温度类自动（带回差）；写失败/手动不能 |
| 默认温度 | 68°C（SoC 结温） | 72°C（SoC）/ 45°C（电池） |

详见 [docs/05-保护开关设计.md](docs/05-保护开关设计.md)。

## 充电功率曲线：已移除

1.0.51 起整体删除。原因是实测结论：**iOS 16.5 的充电 IC 不接受用户态写入**，
任何通过 IOKit 属性压低充电电流的尝试都会退到"只记录、不写入"，实际电流不变。
留着一个看起来能调、实际不生效的开关，比没有更糟。

原理与证据见 [docs/02-充电功率原理.md](docs/02-充电功率原理.md)。

## 目录

```
Makefile                     theos 主构建
ThermalGuard.plist           注入过滤：只进 thermalmonitord
entitlements.plist           platform-application + no-sandbox
layout/DEBIAN/
  control                    包元信息
  postinst                   装完 killall thermalmonitord + 写默认偏好
src/
  Tweak.x                    ★ 主体：hooks + 主循环 + 状态文件
  TGProtect.{h,m}            ★ 温控接管：21 个 hook 与属性拦截
  TGSafetyCore.{h,c}         ★ 保护开关判定核心（纯 C，可单测）
  TGSafety.{h,m}             保护开关的 ObjC 包装
  TGHistoryCore.{h,c}        ★ 记录核心：环形缓冲（纯 C，可单测）
  TGHistory.{h,m}            记录的 ObjC 包装 + 落盘 + CSV
  TGSafeBoot.{h,c}           ★ 崩溃循环自保护（纯 C，可单测）
  TGSensor.{h,m}             温度 / 亮度 / 充电态读取
  TGConfig.{h,m}             偏好装载、机型表
  TGCompat.{h,m}             libroot 运行期 dlopen（roothide 裸名优先）
  TGHooks.h                  DeviceMonitor 私有接口声明
  TGLog.h                    日志
prefs/                       设置面板（PSListController）
sb/                          SpringBoard 侧：只用来屏蔽粘贴横幅
tests/
  test_guard.c               保护开关测试
  test_history.c             记录核心测试
  test_safeboot.c            崩溃循环保护测试
docs/                        设计说明、验证清单、安全指南、变更记录
.github/workflows/build.yml  云端出包 + 三个 host-test
```

## 构建与发布

**云端（推荐）**：改好 `layout/DEBIAN/control` 里的 `Version:`，推到 GitHub，
到 **Actions → build-deb-macos → Run workflow** 点一下即可。

参数保持默认（`scheme=roothide`、`archs=arm64 arm64e`、`publish=true`），跑完
**自动生成 Release 并挂上 deb**，不需要再手动下载再上传。

版本号只维护一处：`layout/DEBIAN/control` 的 `Version:`，workflow 从这里读。
详细流程见 [docs/08-GitHub操作流程.md](docs/08-GitHub操作流程.md)。

**本机构建**：

```bash
export THEOS=~/theos
make package FINALPACKAGE=1 ARCHS="arm64 arm64e" THEOS_PACKAGE_ARCH=iphoneos-arm64e \
     _THEOS_PLATFORM_DPKG_DEB_COMPRESSION=gzip
```

roothide 环境加 `THEOS_PACKAGE_SCHEME=roothide`。macOS 上 theos 默认用 lzma 压缩，
系统没装 `xz` 会报 `exec of lzma failed`，所以加 gzip。详见 [MAC-README.md](MAC-README.md)。

## 安装

```bash
scp packages/com.noct.thermalguard_*.deb root@<ip>:/tmp/
ssh root@<ip> 'dpkg -i /tmp/com.noct.thermalguard_*.deb && killall thermalmonitord'
```

装完默认全部功能关闭，去设置里逐项打开。

## 确认它真的在跑

状态文件每 2 秒刷新，年龄 < 10 秒 = 插件活着：

```bash
ssh root@<ip> 'python3 -c "
import plistlib,time
d=plistlib.load(open(\"/var/mobile/Library/Preferences/com.noct.thermalguard.status.plist\",\"rb\"))
print(d[\"version\"], round(time.time()-d[\"updated\"]/1000,1))
"'
```

各功能是否生效（只由对应开关决定）：

| 状态字段 | 由谁决定 |
|---|---|
| `throttleActive` | 只由「关闭温度降频」 |
| `antiDim` | 只由「屏幕不因发热变暗」 |
| `bkWriteSeen` / `bkWriteBlock` | 防暗屏实际拦到了多少 |
| `historySampleCount` | 记录累积的样本数 |

**状态文件不刷新**先查崩溃循环计数 —— 180 秒内重启 4 次插件会自禁用：

```bash
ssh root@<ip> 'rm -f /var/mobile/Library/Preferences/com.noct.thermalguard.boot.plist'
ssh root@<ip> 'killall thermalmonitord'
```

## 设计取舍

**只注入 thermalmonitord** —— 它持有 `CommonProduct` 和 `MitigationController`
的实例。不注入 SpringBoard 主进程做温控，所以 hook 面只有 21 个。
（`sb/` 里那个 dylib 只负责拦截顶部横幅，与温控逻辑完全解耦。）

**不改系统配置文件** —— 所有干预都在 IOKit 属性层和 ObjC 方法层完成，
不写任何持久化的系统 plist。改数据在 iOS 升级后容易静默失效且难回滚，
改行为可观测、可计数、可一键关闭。

**不伪造温度** —— 保留系统真实读数。全伪造会让设备失去过热关机的最后一道保护，
代价远大于收益。

**判定核心是纯 C** —— 算法能脱离 iOS 环境验证。CI 每次编译真 C 代码跑断言。

**不做假设** —— 状态面板如实显示每个计数器是 0 还是非 0，不假装生效。

## 支持范围

| 项 | 范围 | 状态 |
|---|---|---|
| CPU 架构 | arm64e（A12 及以上） | 包声明 `iphoneos-arm64e`，A11 及更早装不上 |
| 机型 | **仅 iPhone** | 见下方说明 |
| iOS | ≥ 15.0 | 但只在 16.5.1 上实测过 |
| 越狱 | roothide（ElleKit） | 实测通过；rootless 布局可构建，未独立验证 |

**iPad 暂不支持。** 原因不是架构问题（iPad 也是 arm64e），而是机型表：

插件需要知道机型的大核标称频率，用来给 CPU 上限做钳制。iPhone 一个系列对应
一颗芯片，能精确查表；iPad 同一个 identifier 前缀下混着多代芯片
（例如 `iPad13,x` 既有 A14 的 Air 4，也有 M1 的 Pro 5），光看前缀判断不出来。

现在 iPad 会走「未知机型」兜底，把所有 iPad 一律当成 3000 MHz。而钳制只会向下压 ——
对 M 系列 iPad（3.2–4.4 GHz）这意味着**真的会压低性能**。

所以在补齐准确机型表之前，**不要在 iPad 上装**。

其他没实测过的 iPhone / iOS 组合：装了不会崩溃（每个 hook 类都有存在性判断，
类不存在就跳过并记日志），但功能是否真的生效要看状态文件里的 `hookCount`
（正常是 21）和三项 `hookSelfTest*`。

## 已知边界

- 控制中心模块未做
- 充电功率控制未做（用户态写不进，见上）
- 防暗屏只覆盖 IOKit 属性这一条路径；`bkWriteSeen=0` 说明系统未走该路径，
  此时不具备可观测性（不是失效，是无需触发）
- 无线充电相关属性不干预
- 单机测试前先读 [docs/07-单机测试安全指南.md](docs/07-单机测试安全指南.md)

## 崩溃循环保护

注入的是 `thermalmonitord` —— iOS 的温控守护进程。%ctor 崩了 launchd 会立刻
重拉再崩，形成崩溃循环，整机温控与电池上报全丢。

`TGSafeBoot` 在 %ctor 第一行做判定：3 分钟内启动超过 4 次就本次不装任何 hook。
恢复只需删除 `/var/mobile/Library/Preferences/com.noct.thermalguard.boot.plist`，
或直接 `dpkg -r com.noct.thermalguard`。`postinst` 每次安装会自动清计数。

## 授权

GPL-3.0。见 [LICENSE](LICENSE)。

第三方来源与出处说明见 [CREDITS.md](CREDITS.md)。
