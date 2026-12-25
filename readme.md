# Gemini Desktop 登录修复

用于修复 Gemini Windows 客户端原生登录不走系统代理的小工具。修复后无需开启 TUN 模式即可使用。

注意不是反重力！反重力最新版已经支持系统代理。

### 快速开始

- 点击 **[此处](https://github.com/AomiRaku/gemini-login-fix/releases/latest/download/Gemini-Login-Fix.zip)** 下载最新版本修复工具！或前往 Releases 页面手动下载。
- 解压整个压缩包后，双击运行 `启动-Gemini修复工具.cmd` （一般情况下不需要管理员权限）。工具会自动定位到 Gemini 位置并检测。
- 按照界面提示进行修复或恢复原版。
- Gemini 客户端更新后需要再次执行修复。

### 常见问题

- 用之前Gemini记得更到最新版本！截止本公具发布时的Gemini最新版本是1.29。
- 如果Gemini提示“出了点问题”，尝试以下操作：
1. 退出已有的登录，重新尝试登录。
2. 卸载Gemini重新安装，先不要登录，先修复再登录。
3. 记得关闭TUN再试试。
4. 让其他Agent检查一下Gemini客户端的问题日志，尝试帮你解决。提示词： `
   帮我检查一下我的 Gemini 电脑版出了什么问题，一直提示“出了点问题”。可以看一下 Gemini 电脑版的日志。` 。

- 修复一次后就能正常使用了，不需要每次都修复。但是当 Gemini 客户端更新后，需要重新修复一次。因为更新会覆盖掉修改的文件。

### 修复原理

Gemini 客户端基于 Electron，其 `main.js` 中的 `enableProxyResolver` 默认被设为 `q7()`，导致原生登录请求绕过系统代理。工具将其等长替换为 `true`，使登录请求经过系统代理，并同步更新 `app.asar` 头部的 `main.js` 完整性哈希与 `Gemini.exe` 内嵌的 asar 头哈希，以通过 Electron 完整性校验。

### 文件结构

- `启动-Gemini修复工具.cmd`：打开图形界面，自动检测当前版本是否已修复，可执行修复或恢复原版。
- `GeminiPatchTool.ps1`：检测与补丁逻辑（修改 `main.js` 中的 `enableProxyResolver`，同步 asar 头完整性哈希与 `Gemini.exe` 内嵌头哈希）。
- `backup/`：各版本原始 `app.asar` 和 `Gemini.exe` 的备份。

***

### 看看我的其他项目？
[FontFox](https://github.com/AomiRaku/font-fox)：一个由 Rust+Tauri 驱动的 Windows 端流畅易用的字体管理器。

[Halftone Factory](https://github.com/AomiRaku/Halftone-Factory)：一个半调网点图像生成器。

[Litestart](https://github.com/XingYueFox/Litestart)：可定制的极简浏览器类原生起始页。
