# mac-clamshell

轻量级 macOS 单文件脚本，同时实现 **电源感知的合盖不睡眠** + **合盖自动锁屏**。

脚本内置原生 Swift 源码，无第三方依赖；全部基于 macOS IOKit 事件驱动（零轮询、几乎不占资源）。

## 功能特点

- **插电合盖不睡眠，拔电自动恢复睡眠**：通过 `LaunchDaemon` 监听电源变化，插电自动启用 `pmset -a disablesleep 1`，拔电后经过 2 秒防抖自动恢复 `disablesleep 0`（防止装包耗电发热）。
- **可选低电量保护（`--battery-min`）**：支持在电池模式下也保持合盖不睡，直到电量低于指定阈值自动恢复允许睡眠。
- **合盖自动锁屏**：通过用户级 `LaunchAgent` 监听 `IOPMrootDomain` 合盖事件，合盖瞬间调用系统原生 `SACLockScreenImmediate` 锁屏，不触发系统睡眠。
- **智能兼容外接显示器**：默认仅在无外接显示器时合盖锁屏（接外接屏时保持解锁，方便合盖桌面模式）；可选 `--always-lock` 强制一律锁屏。

## 环境要求

- macOS（支持 Apple Silicon）
- Xcode Command Line Tools（提供 `swiftc`，如未安装可运行 `xcode-select --install`）

## 快速开始

```bash
chmod +x mac-clamshell.sh

# 默认模式：插电合盖不睡 + 无外接屏合盖锁屏，拔电自动恢复睡眠
sudo ./mac-clamshell.sh install
```

可选参数：

```bash
# 电池电量 >= 30% 时也保持合盖不睡，低于 30% 自动恢复允许睡眠
sudo ./mac-clamshell.sh install --battery-min 30

# 无论是否连接外接显示器，合盖一律锁屏
sudo ./mac-clamshell.sh install --always-lock
```

安装完成后脚本会自动注册到 `/usr/local/bin/mac-clamshell`，之后可在任意终端直接使用短命令。

## 常用命令

```bash
# 查看运行状态、电源/电量、睡眠开关、显示器状态与最近日志（无需 sudo）
mac-clamshell status

# 临时停用并恢复系统正常睡眠（disablesleep 0）
sudo mac-clamshell off

# 重新启用（或附加新参数更新策略）
sudo mac-clamshell on

# 彻底卸载并恢复默认睡眠设置
sudo mac-clamshell uninstall
```

## 工作原理

安装后会编译生成单个原生二进制 `/usr/local/libexec/mac-clamshell-d`，由两个轻量系统服务以不同模式运行：

1. **电源守护（`/Library/LaunchDaemons/com.user.mac-clamshell.power.plist`，`root`）**：通过 `IOPSNotificationCreateRunLoopSource` 监听电源和电量事件，按策略切换 `pmset -a disablesleep`。
2. **锁屏代理（`~/Library/LaunchAgents/com.user.mac-clamshell.lock.plist`，当前用户 `Aqua` 会话）**：通过 `IOServiceAddInterestNotification` 监听 `IOPMrootDomain` 的 `AppleClamshellState` 变化，合盖时调用 `SACLockScreenImmediate`。

## 日志路径

- 电源守护日志：`/var/log/mac-clamshell-power.log`
- 锁屏代理日志：`~/Library/Logs/mac-clamshell-lock.log`
