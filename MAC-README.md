# ThermalGuard —— macOS 工作副本

这份目录是从 Windows 工程整理出来的，已做三件事：

1. 删掉了所有本机构建缓存（`.zb` `.zc` `.yamlpkg` `.tmpdir` `toolchain/ziglang` 等），只留源码
2. 全部文本文件转成 **LF** 行尾（macOS 上 make / bash 直接可用）
3. `ARCHS` 恢复成 **arm64 arm64e**，并把工具脚本改成用 Xcode 的 clang + xcrun

---

## 一、一次性准备

```bash
# 1) Xcode 命令行工具
xcode-select --install
xcode-select -p          # 必须指向 /Applications/Xcode.app/Contents/Developer

# 2) theos（装到 ~/theos，不用 sudo）
bash -c "$(curl -fsSL https://raw.githubusercontent.com/theos/theos/master/bin/install-theos)"

# 3) 自检
echo "$THEOS"            # 若无输出，echo 'export THEOS=~/theos' >> ~/.zshrc
ls "$THEOS/makefiles"    # 能列出就知道装好了
```

---

## 二、构建

```bash
cd ThermalGuard-mac
chmod +x build-macos.sh
./build-macos.sh                # 默认 roothide，arm64 + arm64e
```

产物：

```
packages/com.noct.thermalguard_1.0.0_iphoneos-arm64.deb
```

只要单架构时：

```bash
ARCHS="arm64" ./build-macos.sh roothide
```

> 为什么 macOS 上可以编 arm64e：Xcode 自带的 `ld64` 支持
> `ARM64_RELOC_AUTHENTICATED_POINTER`。GitHub Actions 的 Ubuntu runner 用的是
> `ld64.lld`，所有发行版（≤21.x）都缺这个 reloc 的支持，所以 Linux 那份
> workflow 只能出 arm64 —— 这是 macOS 副本存在的意义。

---

## 三、装到手机

```bash
IP=192.168.1.100     # ← 手机 IP

scp -P 22 packages/com.noct.thermalguard_1.0.0_iphoneos-arm64.deb root@$IP:/var/mobile/Downloads/

ssh -p 22 root@$IP '
  dpkg -i --force-depends --force-architecture \
    /var/mobile/Downloads/com.noct.thermalguard_1.0.0_iphoneos-arm64.deb
'
```

强装是为了绕开 `preferenceloader` 依赖（roothide Bootstrap 不一定带）。
hook 本身由 ElleKit 提供，缺这个依赖不影响加载。

装完验三行日志：

```bash
ssh -p 22 root@$IP 'log show --last 2m --predicate "eventMessage CONTAINS \"ThermalGuard\"" --style compact | tail -20'
```

期望：

```
[ThermalGuard] 曲线自检通过
[ThermalGuard] 保护开关自检通过
[ThermalGuard] 就绪：mode=0 throttle=0 dim=0 ... 阀=1@55°C
```

此时所有功能默认关闭，系统行为与没装一致 —— 详见 `docs/07-单机测试安全指南.md`。

---

## 四、改代码后怎么验

```bash
./build-macos.sh          # 单元测试 + plist + Logos 展开编译 + 打包，一条命令全跑
```

单独跑某一项：

```bash
cc -std=c11 -O2 src/TGCurve.c tests/test_curve.c -lm -o /tmp/t && /tmp/t
python3 tools/verify_tweak.py          # Tweak.x 用 Xcode clang 编一遍
```

---

## 五、目录说明

```
ThermalGuard-mac/
├── Makefile                 tweak 主工程（ARCHS = arm64 arm64e）
├── build-macos.sh           一键构建
├── src/                     全部 C / ObjC / Logos 源码
│   ├── Tweak.x              Logos 入口（%hook / %ctor）
│   ├── TGCharger.m          充电限流执行层（L1–L4 梯子）
│   ├── TGCurve.c            温度→瓦数曲线（纯 C，带 515 条断言）
│   ├── TGSafetyCore.c       保护开关状态机
│   ├── TGSafeBoot.c         崩溃循环保护
│   └── ...
├── prefs/                   设置面板（PreferenceBundle 子工程）
├── layout/                  deb 安装布局 + control + postinst
├── docs/                    00–08 全套设计与验证文档
├── tests/                   纯 C 单元测试 + Python 镜像测试
├── tools/
│   ├── verify_tweak.py      Logos 展开后用 Xcode clang 编译验证
│   ├── patch_auth_relocs.py Linux CI 专用（把 arm64e 的 auth reloc 降级）
│   └── publish.py           没有 git 时用 GitHub API 推代码
├── .github/workflows/
│   ├── build.yml            Ubuntu runner（只能出 arm64）
│   └── build-macos.yml      macOS runner（出 arm64 + arm64e，推荐）
└── ThermalGuard.plist       注入过滤：只进 thermalmonitord
```

---

## 六、两个已知点

**1. 设备架构决定一切**

```bash
ssh -p 22 root@<ip> 'uname -m'
```

- `arm64`（A11 及以下，relaxin/checkm8）→ 单架构 arm64 就够
- `arm64e`（A12 及以上）→ 必须带 arm64e slice，否则注入不进 `thermalmonitord`

**2. 依赖强装**

`Depends: mobilesubstrate, preferenceloader`。roothide 上 `mobilesubstrate`
由 ElleKit 提供，`preferenceloader` 可能缺席，Sileo 会拦；用 `dpkg --force-depends`
直接装。
