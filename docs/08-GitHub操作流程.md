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

## 二、在 Actions 里出包

1. 仓库页面 → **Actions**
2. 左侧选 **build-deb**
3. 右侧 **Run workflow**
   - `scheme`：按越狱环境选
     - `roothide` —— roothide Bootstrap（iPhone 14 Pro + iOS 16.5.1 实测用这个）
     - `rootless` —— 普通 rootless（Dopamine 等）
     - `rootful` —— 传统越狱（`/Library`）
4. 点 **Run workflow**

构建约 3–5 分钟。跑完后：

- 当次 run 页面底部 **Artifacts** → 下载 zip → 里面是 `.deb`
- 同时会有四个 **host-tests** job 先跑，纯 C 测试不过就不会进构建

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
