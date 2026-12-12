# 08 GitHub 操作流程（出包）

目标：让 Actions 编译出 deb，或在本机直接构建。

## 一、首次推送到 GitHub

**注意 `.github` 目录**：Windows 资源管理器不显示点开头文件，用网页拖拽上传
会漏掉 `.github/workflows/`，导致 Actions 里看不到 `build-deb`。
用命令行推，或者确认那个目录确实在。

```bash
cd ThermalGuard-main

git init
git add -A
git commit -m "ThermalGuard 1.0.59"

# 在 GitHub 网页上先建一个空仓库（不要勾 README / .gitignore / LICENSE）
git remote add origin https://github.com/<用户名>/<仓库名>.git
git branch -M main
git push -u origin main
```

推之前确认 `.gitignore` 已经把构建产物挡住了：

```
packages/
.theos/
_obj/
*.deb
```

## 二、出包 + 发布（一次点完）

发布只要改一个地方：**`layout/DEBIAN/control` 的 `Version:`**。
workflow 会从这里读版本号，不用再改别处。

1. 改 `layout/DEBIAN/control` 的 `Version:`
2. 提交推送
3. 仓库页面 → **Actions** → 左侧 **build-deb-macos**
4. 右侧 **Run workflow**，三个参数保持默认：

   | 参数 | 默认 | 说明 |
   |---|---|---|
   | `scheme` | `roothide` | roothide Bootstrap 用这个；rootless / rootful 按需选 |
   | `archs` | `arm64 arm64e` | 双架构 fat 二进制 |
   | `publish` | **true** | 构建成功后自动建 Release 并挂 deb |

5. 点 **Run workflow**

构建约 3–5 分钟。跑完后自动得到：

- **一个 Release**，tag 名 = `control` 里的 `Version`（如 `1.0.60`），附件是 `.deb`
- 当次 run 页面底部的 **Artifacts** 也有一份同样的包

先跑的 `host-tests` 是三套纯 C 单测，不通过就不会进入构建，也就不会发版。

### 两种触发方式的 tag 命名

| 触发方式 | Release 的 tag |
|---|---|
| 手动 Run workflow | `control` 里的版本号，如 `1.0.60` |
| 推 `v*` tag | 原样用 tag 名，如 `v1.0.61` |

想让编号统一，就用**手动 Run** 的方式发版，别推 tag。

### 只想出包不发布

把 `publish` 取消勾选。包仍在 Artifacts 里，但不会建 Release。

### 发布失败怎么办

`publish` 步骤用的是第三方 action `softprops/action-gh-release`。
如果失败，通常是 `permissions` 不对——workflow 顶部必须有：

```yaml
permissions:
  contents: write
```

`GITHUB_TOKEN` 默认只有只读权限，改不了 Release。

## 三、本机构建（不想等 Actions）

见 [MAC-README.md](../MAC-README.md)。

## 四、推代码时的常见问题

**`schannel: SEC_E_NO_CREDENTIALS`**

Windows 上 git 用 schannel 后端时常见。换 macOS / Linux，或用
`git -c http.sslBackend=openssl`。

**Actions 里没有 build-deb**

`.github/workflows/` 没推上去。`git ls-tree -r HEAD --name-only | grep github` 确认。

**构建成功但装不上**

检查 `scheme` 选对没有。roothide 环境装 rootless 包会装到 `/var/jb` 而不是
roothide 的随机根，插件不生效。
