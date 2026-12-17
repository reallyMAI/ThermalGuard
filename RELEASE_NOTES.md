# ThermalGuard 1.0.68 — 更新说明

## 本版修复

- **修复「查看状态」里安全阀被关闭后仍显示 CLOSED（接管中）的歧义。**
  以前「已启用但温度没到」和「用户把安全阀关了」都显示 `CLOSED（接管中）`，
  看起来像关闭没生效。现在状态里区分出 `valveEnabled`：
  - 未启用：`已关闭（未启用，不触发）`
  - 已启用但未超温：`CLOSED（接管中）`
  - 超温/读温失败：`OPEN（已交还系统）`
- **保护开关同样区分**：未启用时显示 `已关闭（未启用）`，
  不再把未启用误报成「正常（接管中）」。

## 1.0.67 更新说明（保留）

- 走势图改为一行显示；字符换成方块 `▁▂▃▄▅▆▇█`。
- 1.0.66 以来的修复：roothide 下 substrate 依赖路径、状态指标去重、
  「状态更新：N 秒前」、走势图乱码、崩溃计数清理。

## 支持范围

- 机型：仅 iPhone（iPad 暂不支持）
- iOS：15.0 以上
- 越狱：roothide（ElleKit）实测通过
- CPU：arm64e

## 安装

```bash
dpkg -i com.noct.thermalguard_1.0.68_iphoneos-arm64e.deb
```

安装后重启 `thermalmonitord` 生效：`killall thermalmonitord`
