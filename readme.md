# Gemini Desktop 登录修复

用于修复 Gemini Windows 客户端原生登录不走系统代理的小工具。

### 快速开始

- 前往 [Releases 页面](https://github.com/AomiRaku/gemini-login-fix/releases) 下载最新版本。
- 双击运行 `启动-Gemini修复工具.cmd` （一般情况下不需要管理员权限）。工具会自动定位到 Gemini 位置并检测。
- 按照界面提示进行修复或恢复原版。
- Gemini Desktop 更新后需要再次执行修复。

### 文件结构

- `启动-Gemini修复工具.cmd`：打开图形界面，自动检测当前版本是否已修复，可执行修复或恢复原版。
- `GeminiPatchTool.ps1`：检测与补丁逻辑（修改 `main.js` 中的 `enableProxyResolver`，同步 asar 头完整性哈希与 `Gemini.exe` 内嵌头哈希）。
- `backup/`：各版本原始 `app.asar` 和 `Gemini.exe` 的备份。
