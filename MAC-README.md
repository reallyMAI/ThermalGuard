# ThermalGuard —— macOS 构建说明

本仓库可直接在 macOS 上编译，也可以交给 GitHub Actions 出包。
下面只写在 Mac 本地构建的步骤。

## 一、准备

```bash
# 1) Xcode 命令行工具
xcode-select --install
xcode-select -p          # 必须指向 Xcode.app/Contents/Developer

# 2) theos（装到 ~/theos，不用 sudo）
bash -c "$(curl -fsSL https://raw.githubusercontent.com/theos/theos/master/bin/install-theos)"

# 3) ldid（签名用，theos 不自带）
brew install ldid

# 4) 自检
echo "$THEOS"            # 若无输出，echo 'export THEOS=~/theos' >> ~/.zshrc
ls "$THEOS/makefiles"    # 能列出即可
```

## 二、构建

```bash
export THEOS=~/theos

# 普通（rootless / rootful 都能装）
make package FINALPACKAGE=1 ARCHS="arm64 arm64e" \
     THEOS_PACKAGE_ARCH=iphoneos-arm64e \
     _THEOS_PLATFORM_DPKG_DEB_COMPRESSION=gzip

# roothide 环境（需要先装 roothide 的 theos scheme）
make package FINALPACKAGE=1 ARCHS="arm64 arm64e" THEOS_PACKAGE_SCHEME=roothide \
     THEOS_PACKAGE_ARCH=iphoneos-arm64e \
     _THEOS_PLATFORM_DPKG_DEB_COMPRESSION=gzip
```

产物在 `packages/`。

两个额外参数的必要性：

- `THEOS_PACKAGE_ARCH=iphoneos-arm64e` —— 不加的话包声明是 `iphoneos-arm64`，
  与已装版本对不上，dpkg 升级会报架构不匹配。
- `_THEOS_PLATFORM_DPKG_DEB_COMPRESSION=gzip` —— macOS 不自带 `lzma`，
  theos 默认用它压缩 `data.tar`，不加会报 `open2: exec of lzma -c9 failed`。
  代价只是包略大，dpkg 完全兼容。

## 三、只跑单元测试（不构建）

三套核心都是纯 C，不需要 theos 和 iOS SDK：

```bash
cc -std=c11 -O2 src/TGSafetyCore.c  tests/test_guard.c    -lm -o /tmp/t && /tmp/t
cc -std=c11 -O2 src/TGHistoryCore.c tests/test_history.c  -lm -o /tmp/t && /tmp/t
cc -std=c11 -O2 src/TGSafeBoot.c    tests/test_safeboot.c -lm -o /tmp/t && /tmp/t
```

期望：

```
42 项检查，0 项失败      # TGSafetyCore
48 项检查，0 项失败      # TGHistoryCore
38 项检查，0 项失败      # TGSafeBoot
```

## 四、目标环境

| 项 | 值 |
|---|---|
| 设备 | iPhone 14 Pro（iPhone15,2） |
| 系统 | iOS 16.5.1（20F75） |
| 越狱 | roothide + ElleKit |
| SDK | iPhoneOS16.5.sdk |
| 最低支持 | firmware >= 15.0 |

## 五、常见问题

**`'roothide' package scheme does not exist`**

本机 theos 没装 roothide scheme。要么先装它，要么用默认 scheme 构建
（默认构建的包在 roothide 上也能装，只是路径布局不同）。

**`ldid: command not found`**

`brew install ldid`。编译本身已经完成，只差签名这一步。

**`make: Nothing to be done`**

`make clean` 后再构建。
