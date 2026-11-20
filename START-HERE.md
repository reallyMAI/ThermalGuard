# 从这里开始

你现在的下一步只有一件事：**把包构建出来，装到手机上**。
下面是完整清单，按顺序打勾即可。

---

## 第 1 步：推代码（5 分钟）

项目已经 `git init` 并提交好了（commit `c98188f`，53 个文件）。

### 路线 A：有 GitHub token（推荐，不受本机 git TLS 影响）

```bash
cd "C:/Users/AORUS/Desktop/新建文件夹/05-项目-温控充电管家/ThermalGuard"

# 一次性设置
export GITHUB_TOKEN=ghp_你的token
export GITHUB_USER=你的用户名

# 一条命令做完：建仓 → 推送 → 触发 roothide 构建 → 等产物
python tools/publish.py all
```

token 生成：GitHub → Settings → Developer settings → Personal access tokens
→ Fine-grained tokens → Generate new token
权限勾 **Administration: Read and write** + **Contents: Read and write**

### 路线 B：直接用 git

```bash
cd "C:/Users/AORUS/Desktop/新建文件夹/05-项目-温控充电管家/ThermalGuard"
git remote add origin https://github.com/<你的用户名>/thermalguard.git
git branch -M main
git push -u origin main
```

推完去仓库的 **Actions** 页面 → 左侧 `build-deb` → **Run workflow**
→ scheme 选 **roothide** → Run。

---

## 第 2 步：下载 deb（构建约 3–5 分钟）

Actions 跑完后，当次 run 页面底部有 artifact：

```
ThermalGuard-roothide  →  ThermalGuard-roothide.zip
```

解压得到 `com.noct.thermalguard_1.0.0_iphoneos-arm64.deb`。

**只下 roothide 那一个**，别拿错（rootful/rootless 装了不加载）。

---

## 第 3 步：装到手机

### 有 SSH（推荐）

```bash
# 先确认能连上（端口看你越狱工具，roothide 通常是 22）
ssh root@<手机IP> 'uname -a'

# 传包 + 装
scp com.noct.thermalguard_1.0.0_iphoneos-arm64.deb root@<手机IP>:/tmp/
ssh root@<手机IP> 'dpkg -i /tmp/com.noct.thermalguard_1.0.0_iphoneos-arm64.deb'
```

`postinst` 会自动 `killall thermalmonitord`，不用手动重启。

### 没有 SSH

把 deb 传进手机（爱思助手 / Filza / AirDrop 到某处），然后用 Filza 的
「文件管理器 → 找到 deb → 点击 → 安装」，或用 Sileo 的「本地安装」。

---

## 第 4 步：确认加载成功（关键，1 分钟）

```bash
ssh root@<手机IP> 'log show --last 2m --predicate "eventMessage CONTAINS \"ThermalGuard\"" --style compact | tail -30'
```

**必须看到这几行**：

```
[ThermalGuard] 曲线自检通过
[ThermalGuard] 保护开关自检通过
[ThermalGuard] 就绪：mode=0 throttle=0 dim=0 curve=0 30.0→43.0°C 27→15W 阀=1@55°C
```

看到 `崩溃循环保护已触发` → 说明崩了，按 `docs/07-单机测试安全指南.md` 第二节处理。

没看到任何 ThermalGuard 日志 → 插件没加载。检查：
```bash
ssh root@<手机IP> 'ls -l /var/jb/Library/MobileSubstrate/DynamicLibraries/ThermalGuard*'
ssh root@<手机IP> 'ps aux | grep thermalmonitord'
```

---

## 第 5 步：按顺序开功能（这才是真正的测试）

设置 → **ThermalGuard**，面板在「设置」里往下翻。

严格按这个顺序，**每步确认没问题再走下一步**：

| 阶段 | 操作 | 看什么 | 风险 |
|---|---|---|---|
| 1 | 只打开总开关 | 「查看温度」能读到 SoC 结温和电池温度 | 零，不写硬件 |
| 2 | 打开「关闭温度降频」 | CPU 上限 = 标称，跑游戏不掉帧 | 低，有安全阀 |
| 3 | 打开「启用手动档位」→ 选「慢充 12W」 | **执行层显示 L1/L2/L3 还是 L4**、实际输入掉不掉 | 低 |
| 4 | 选「暂停充电 2.5W」 | 实际输入 2–4W，但还在充 | 中，发现掉电立刻切回自动 |
| 5 | 关手动档位，打开充电曲线 | 目标瓦数随温度下降 | 低 |
| 6 | 把 SoC 跳闸温度调到 45°C | 应立刻跳闸并交还系统 | 零，可逆 |

**阶段 3 是全局关键点**。它一次性回答两个问题：

- 这台机器能不能真正限流（执行层是 L1/L2/L3 就说明能，L4 说明只能降频）
- relaxin 的注入是否覆盖了 thermalmonitord

---

## 第 6 步：把结果告诉我

阶段 3 之后，把这两样发出来：

```bash
# 1) 状态快照
ssh root@<手机IP> 'plutil -p /var/mobile/Library/Preferences/com.noct.thermalguard.status.plist'

# 2) 最近日志
ssh root@<手机IP> 'log show --last 10m --predicate "eventMessage CONTAINS \"ThermalGuard\"" --style compact | tail -50'
```

重点看 `charge_actuatorLevel`：

| 值 | 含义 | 影响 |
|---|---|---|
| 1/2/3 | 能真正限流 | 全部功能可用 |
| 4 | 只能降 CPU 功耗 | 充电曲线变成"降频代偿"，效果打折 |

拿到这个数字，就能确定接下来要做什么优化。

---

## 出事怎么办（三道保险）

1. **崩溃循环保护**：3 分钟内启动超 4 次 → 自动不装 hook，手机照常使用
2. **默认全关**：装完只有总开关是开的，其余逐项手开
3. **物理复位**：充电限流是会话级的，**拔掉充电器再插上就恢复原值**

一键卸载：
```bash
ssh root@<手机IP> 'dpkg -r com.noct.thermalguard && killall thermalmonitord'
```

---

## 现在就做这一条

```bash
cd "C:/Users/AORUS/Desktop/新建文件夹/05-项目-温控充电管家/ThermalGuard" && \
export GITHUB_TOKEN=ghp_你的token && export GITHUB_USER=你的用户名 && \
python tools/publish.py all
```

没有 token 就走路线 B 的 `git push`。
