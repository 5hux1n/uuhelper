<p align="center">
  <img src="assets/icon.png" width="108" height="108" alt="uu 远控增强" />
</p>

# uu 远控增强

UU 远程 iOS 客户端增强插件，支持 iOS 15.0 及以上。按需启用常用组合快捷键、圆盘鼠标滚轮和快捷切屏，并默认屏蔽运行环境安全风险提示弹窗。

当前版本：**1.2.0**。适配 UU 4.42.0 及以上客户端版本，不按客户端版本号限制启用。

若 App 已通过 TrollFools 等工具注入 uuhelper，请先处理原注入再安装 DEB，避免同一插件被重复加载。

## 功能

- **电脑键盘常用组合键**：在组合键模式下，将下方原符号按键替换为 6 个常用快捷组合键：`Shift+Enter`、全选（`⌘A` / `Ctrl+A`）、撤销（`⌘Z` / `Ctrl+Z`）、剪切（`⌘X` / `Ctrl+X`）、复制（`⌘C` / `Ctrl+C`）、粘贴（`⌘V` / `Ctrl+V`）。自动识别被控电脑系统使用 Mac ⌘ 或 Windows Ctrl。
- **圆环虚拟滚轮**：将原生虚拟鼠标中间滚轮改为双层圆圈转盘效果，逆时针转圈向上滚动，顺时针转圈向下滚动，并根据旋转角速度自适应映射滚动速度。
- **快捷切屏**：将远控工具栏中的「展开所有窗口」「显示桌面」替换为「显示器1」「显示器2」，并高亮当前显示器。没有双显示器需求时可单独关闭。
- **环境安全风险弹窗屏蔽**：默认启用，纯 Objective-C Runtime 拦截 UU 远程的“运行环境有安全风险”类提示弹窗，不修改任何可执行代码页，无需开关配置。
- **App 内设置**：从 UU「我的 → 设置 → uu 远控增强」进入，使用总开关和各功能开关选择需要的增强；首次使用全部关闭，关闭总开关会保留子设置。

## 使用

安装后彻底退出并重新打开 UU，在「我的 → 设置 → uu 远控增强」打开总开关，再选择需要的功能。仅开启总开关不会自动打开其它功能。

合并版包含原「UU远控切屏」的功能，以后只维护 uuhelper。若仍安装旧切屏插件，请先在包管理器移除，避免同时接管工具栏；普通更新不会清除已保存的开关选择。

## 本地构建

运行 `bash scripts/build.sh`，在 `dist/` 生成 `uu远控增强_版本号_rootful.deb`、`uu远控增强_版本号_rootless.deb` 和 `uu远控增强_版本号_roothide.deb`，版本号从实际 DEB 元数据读取。正式混淆构建使用 `OBFUSCATE=1 bash scripts/build.sh`。构建会检查包布局、架构、过滤器及 macOS 归档附属文件。

## 正式版下载

正式版本：**1.2.0**。包名：`uuhelper`（RootHide 为 `uuhelper.roothide`）。

| 环境 | 下载 |
|---|---|
| Rootful | [uuhelper_1.2.0_rootful.deb](https://github.com/5hux1n/uuhelper/releases/download/v1.2.0/uuhelper_1.2.0_rootful.deb) |
| Rootless | [uuhelper_1.2.0_rootless.deb](https://github.com/5hux1n/uuhelper/releases/download/v1.2.0/uuhelper_1.2.0_rootless.deb) |
| RootHide | [uuhelper_1.2.0_roothide.deb](https://github.com/5hux1n/uuhelper/releases/download/v1.2.0/uuhelper_1.2.0_roothide.deb) |

可通过个人插件源 [apt.mjh.im](https://apt.mjh.im/) 直接添加安装。

## 更新日志

### 1.2.0
- 修复快捷切屏动态解析入口时的内存越界闪退问题。

### 1.1.1
- 修复新版 UU 远程（4.52+）快捷切屏失效的问题，兼容 `__objc_stubs` 动态解析切屏入口。

### 1.1.0
- 新增默认启用的运行环境安全风险弹窗屏蔽（纯 Runtime 拦截，无需开关）。
- 移除记忆缩放与位置功能。
- 「关于与支持」新增 TG 频道（[@junhongdev](https://t.me/junhongdev)）入口。
- 新增 Rootful 架构安装包支持。

### 1.0.5
- 适配 UU 远程 4.49.1，恢复画面缩放与视角位置记忆。

### 1.0.4
- 适配 UU 远程 4.48.1，恢复圆盘滚轮功能。

### 1.0.3
- 适配 UU 远程 4.45.0，恢复快捷键、圆盘滚轮与视角记忆。
- 移除客户端版本号限制。

### 1.0.2
- 新增快捷切屏及功能独立开关，统一管理键盘、滚轮和画面增强。
- 适配 UU 远程 4.43.0，恢复快捷键和圆盘滚轮功能。
- 优化切屏及切回前台时的画面刷新与位置恢复。

### 1.0.1
- 修复切回前台后屏幕缩放和定位失效的问题。


### 1.0.0
- 首次正式发布：
  - 新增电脑键盘常用组合键（Shift+Enter、全选、撤销、剪切、复制、粘贴）。
  - 新增虚拟鼠标圆环滚轮转盘与自适应转速调节。
  - 新增多显示屏切换与后台恢复时的视角定位记忆修复。

## 关于与支持

- 作者：[Junhong](https://mjh.im/)
- TG 频道：[@junhongdev](https://t.me/junhongdev)
- 插件源：[apt.mjh.im](https://apt.mjh.im/)
- 反馈：[https://pingme.pm/uuhelper](https://pingme.pm/uuhelper)
- GitHub：[https://github.com/5hux1n/uuhelper](https://github.com/5hux1n/uuhelper)
