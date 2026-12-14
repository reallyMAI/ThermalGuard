# ThermalGuard 1.0.67 — 更新说明

## 本版修复

- **走势图改为一行显示。** 上一版横向 63 列，在手机上折成 4 行，看起来像乱码。
  现在按字体实测宽度自动决定列数，保证只占一行。
- 走势图字符从 ASCII（`.:-=+*#%@`）换成方块（`▁▂▃▄▅▆▇█`），趋势一眼能看出来。

## 1.0.66 以来的重要修复（之前没写进更新说明，补上）

- **修复插件在 roothide 下完全不加载。** dylib 原先链接绝对路径
  `/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate`，该路径在
  `thermalmonitord` 这类平台进程里不存在，dyld 静默拒绝加载 ——
  表现为插件不运行、状态不刷新，而且不产生任何崩溃日志。
  现改为 `@loader_path/.jbroot/usr/lib/libsubstrate.dylib`。
- **修复「查看状态」里指标重复。** SoC 结温、电池温度、充电状态原先各显示两遍，
  而且两个数值不一定相同（一个是面板现读，一个是几秒前的快照）。现在每项只显示一次。
- **删除「CPU 上限」一行。** 防降频关闭时它恒显示「不干预（不降频）」，没有信息量。
- **新增「状态更新：N 秒前」。** 不用再靠警告横幅判断插件是否在刷新。
- **修复走势图乱码。** 方块字符曾被按 MacRoman 解码成 `‚ñÅ` 这种字符。
- **修复重装后崩溃计数不清零。** 安装脚本删错了文件名，导致崩溃循环计数残留。

## 支持范围

- 机型：仅 iPhone（iPad 暂不支持）
- iOS：15.0 以上
- 越狱：roothide（ElleKit）实测通过
- CPU：arm64e

## 安装

```bash
dpkg -i com.noct.thermalguard_1.0.67_iphoneos-arm64e.deb
```

安装后重启 `thermalmonitord` 生效：`killall thermalmonitord`
