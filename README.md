# 小雪

小雪是 macOS 上的 Codex 桌宠。她会显示任务计时、等待批准和完成等状态，也能通过 SSH 跟踪远程任务。仓库包含小雪和婷婷两套外观。

<img src="xiaoxue/Resources/pet-idle.png" width="150" alt="小雪"> <img src="tingting/Resources/Tingting/pet-idle.png" width="150" alt="婷婷">

## 构建

在装有 Xcode Command Line Tools 和 Python 3 的 Mac 上运行 `./build.sh`。脚本会在 `build/` 下新建目录，编译主程序和通知图标助手，为两套应用做本地签名并校验。它不会替换已安装的应用。

## 首次安装

以下步骤适用于全新安装。已有安装时，请先备份应用和支持目录，保留本机任务数据与已有 hooks。

1. 从同一次构建输出中，将 `xiaoxue/小雪.app` 复制到 `/Applications/小雪.app`。
2. 创建 `~/Library/Application Support/Codex Video Pet/`，将仓库根目录的所有 Python 脚本复制进去。将构建出的 `tingting/小雪.app` 整个包复制到该目录并命名为 `.native-avatar-standby`。切换形象时应用会交换这两个包。
3. 在支持目录里运行 `ln -s /Applications/小雪.app 小雪.app`，供任务脚本启动应用。
4. 确认 `~/.codex/` 已存在。在支持目录里运行 `/usr/bin/python3 install-hooks.py`。如果已有 `hooks.json`，脚本会停止，请将脚本中定义的事件处理器合并到原配置，保留原有处理器。
5. 启动小雪，按需授权通知。远程任务使用本机已有的 SSH 别名，可在支持目录运行 `/usr/bin/python3 remote-jobs.py --help` 查看用法。

仓库不包含本机任务状态、SSH 配置、日志或历史安装备份。
