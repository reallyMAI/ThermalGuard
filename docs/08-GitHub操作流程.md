# 08 GitHub 操作流程（出包）

目标只有一个：拿到 `com.noct.thermalguard_1.0.0_iphoneos-arm64.deb`（roothide 版）。

## 本机实测结论（先看这段）

刚在这台机器上验证过：

- **git 直连 GitHub 失败**：`schannel: SEC_E_NO_CREDENTIALS`，且没有 openssl 后端可切 → 路线 C 用不了
- **Python urllib 直连 GitHub 正常**（返回 200）→ 路线 B 可用
- **网页拖拽会漏 `.github` 和 `.gitignore`**：Windows 资源管理器不显示点文件，
  拖进去的文件夹里根本没有 workflow 文件，Actions 里连 `build-deb` 都不会出现

**所以这台机器上唯一可靠的是路线 B（publish.py）。** 它用 os.walk 读本地文件
（能看到隐藏的点文件），用 urllib 推送（绕开坏掉的 git）。

如果之前已经用网页拖过（结构套在 `_upload/` 下、缺隐藏文件），
publish.py 的 push 会自动把多余结构删掉、把隐藏文件补上，直接在现有仓库修正。

---

## 路线 B：publish.py（本机推荐）

### B1 生成 token（只需一次，3 分钟）

1. 浏览器打开 **github.com/settings/developers**
2. **Personal access tokens** → **Fine-grained tokens** → **Generate new token**
3. 填：

   | 字段 | 值 |
   |---|---|
   | Token name | `thermalguard-build` |
   | Expiration | 30 days |
   | Repository access | **All repositories** ← 关键，否则报 403 |
   | Permissions → **Administration** | **Read and write** |
   | Permissions → **Contents** | **Read and write** |
   | Permissions → **Actions** | Read and write |

4. **Generate token** → 立刻复制 `github_pat_...`（只显示一次）

### B2 运行（复制粘贴即可）

```bash
cd "C:/Users/AORUS/Desktop/新建文件夹/05-项目-温控充电管家/ThermalGuard"

export GITHUB_TOKEN=github_pat_粘贴你复制的
export GITHUB_USER=reallyMAI

python tools/publish.py push
python tools/publish.py build roothide
```

> `GITHUB_USER` 用你截图里的 **reallyMAI**。仓库名脚本里写死是 `thermalguard`，
> 和你已建的一致。

`push` 会：收集 56 个文件（含 `.github`、`.gitignore`）→ 删掉之前误传的
`_upload/` 嵌套层 → 在根目录建正确的 tree → 推一个 commit。

`build roothide` 触发构建。然后去 Actions 网页看进度、下载产物。

### B3 下载 deb

Actions 页面点进那条 run，底部 **Artifacts** 点 `ThermalGuard-roothide`，
解压得到 `com.noct.thermalguard_1.0.0_iphoneos-arm64.deb`。产物保留 30 天。

---

## 路线 A：网页拖拽（本机不推荐，仅作说明）

> ⚠️ 这台机器上会漏隐藏文件，导致 workflow 缺失、构建根本不会触发。
> 除非你手动确认 `.github/workflows/build.yml` 和 `.gitignore` 真的传上去了，
> 否则别用这条路。

1. 建仓：名字 `thermalguard`，勾 README
2. Add file → Upload files，把 `_upload/` 里的**内容**（不是 `_upload` 本身）拖进去
3. 拖完检查文件列表顶行**必须有 `.github` 和 `.gitignore`**，且不能套在 `_upload/` 下
4. Commit → Actions → build-deb → Run workflow → scheme=roothide, sdk=16.5

---

## 路线 C：git（本机不可用）

本机 git 的 schannel 坏了且无 openssl 后端，`git push` 会报 `SEC_E_NO_CREDENTIALS`。
换机或修好 git 后才可用：

```bash
git remote add origin https://github.com/reallyMAI/thermalguard.git
git branch -M main && git push -u origin main
```

---

## 三路线对比（本机）

| | A 网页拖拽 | B publish.py | C git |
|---|---|---|---|
| 本机能否用 | 会漏隐藏文件 | **能** | 不能（TLS 坏） |
| 需要 token | 否 | 是 | 是 |
| 修正错误结构 | 手动删 | 自动 | 手动 |

**结论：用路线 B。**

---

## 构建失败怎么定位

| 现象 | 原因 / 处理 |
|---|---|
| Actions 里没有 build-deb | workflow 没传上去 → 用 publish.py push 重传 |
| host-tests 红 | 测试挂了故意不出货，贴日志给我 |
| 铺 SDK 404 | 改 build.yml 的 `SDKS_TAG`，去 theos/sdks/releases 取最新 tag |
| 缺 dylib | Makefile 的 TWEAK_NAME 与 ThermalGuard.plist 名不一致 |

---

## 装完之后回到哪份文档

拿到 deb 后 → `docs/07-单机测试安全指南.md` 的**阶段 0 → 6**。
第一个要确认的是日志里有没有这三行：

```
[ThermalGuard] 曲线自检通过
[ThermalGuard] 保护开关自检通过
[ThermalGuard] 就绪：mode=0 throttle=0 dim=0 curve=0 30.0→43.0°C 27→15W 阀=1@55°C
```
