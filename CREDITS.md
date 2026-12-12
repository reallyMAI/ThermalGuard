# 来源与许可证

## 本项目

ThermalGuard —— 本项目代码以 **GPL-3.0** 发布，全文见 [LICENSE](LICENSE)。

## 第三方来源

本项目在开发过程中参考了以下项目的实现与接口声明：

### be-huge/insulation

- 仓库：https://github.com/be-huge/insulation
- 许可证：**GPL-3.0**
- 参考范围：`src/TGHooks.h` 中的系统私有接口声明
  （`CommonProduct` / `ThermalManager` / `ThermalControl` / `ApplePPMCPU`
  等类的 selector 签名），以及背光组件 `expectsCPMSSupport` 属性的处理思路。

按 GPL-3.0 第 5 条要求，在此保留出处说明。该项目的许可证与本项目一致，
均为 GPL-3.0，源码公开。

## 许可证兼容性

本项目整体以 GPL-3.0 发布，与上述来源的许可证一致。

分发二进制（`.deb`）时，对应源码即本仓库：https://github.com/reallyMAI/ThermalGuard

## 免责

本项目为个人开发的越狱插件，与 Apple Inc. 无关。
使用越狱插件存在设备不稳定、系统更新失效、保修失效等风险，使用者自行承担。
