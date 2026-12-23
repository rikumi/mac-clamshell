#!/usr/bin/env bash
set -euo pipefail

# mac-clamshell: Power-aware lid-close keep-awake + lid-close auto-lock for macOS
# Single self-contained script (bundles Swift daemon/agent source, zero third-party deps).

readonly POWER_LABEL="com.user.mac-clamshell.power"
readonly LOCK_LABEL="com.user.mac-clamshell.lock"
readonly LEGACY_LOCK_LABEL="com.user.lid-lockd"

readonly BIN_DIR="/usr/local/bin"
readonly LIBEXEC_DIR="/usr/local/libexec"
readonly CLI_PATH="${BIN_DIR}/mac-clamshell"
readonly DAEMON_BIN="${LIBEXEC_DIR}/mac-clamshell-d"
readonly POWER_PLIST="/Library/LaunchDaemons/${POWER_LABEL}.plist"
readonly POWER_LOG="/var/log/mac-clamshell-power.log"
readonly SCRIPT_RAW_URL="https://raw.githubusercontent.com/rikumi/mac-clamshell/main/mac-clamshell.sh"

usage() {
    cat <<'EOF'
mac-clamshell — Mac 合盖不睡眠（电源感知）+ 合盖自动锁屏一体化工具

用法:
  sudo mac-clamshell install [选项]     编译安装并启动后台服务（开机自启）
  sudo mac-clamshell on [选项]          启用或快速切换模式（无需重复编译）
  sudo mac-clamshell off                停止服务并恢复正常睡眠（disablesleep 0）
  mac-clamshell status                  查看当前服务、电源、睡眠开关与显示器状态（无需 sudo）
  sudo mac-clamshell uninstall          彻底卸载并恢复系统默认睡眠设置

选项（用于 install / on）:
  --battery-min <1-99>   允许电池模式下也保持合盖不睡，直到电量低于该百分比才自动恢复睡眠
                         （默认不传：仅插电时合盖不睡，拔电 2 秒后自动恢复正常睡眠）
  --no-lock              不锁屏模式：合盖保持不睡眠但不锁屏（建议在家等私密环境使用）
                         （默认不传：无外接显示器合盖时自动锁屏，建议在办公场所使用）
  --always-lock          无论是否连接外接显示器，合盖一律锁屏（与 --no-lock 互斥）
  -h, --help             显示此帮助信息

示例:
  sudo ./mac-clamshell.sh install                  # 办公默认模式：合盖自动锁屏
  sudo ./mac-clamshell.sh install --no-lock        # 居家模式：合盖不锁屏
  sudo mac-clamshell on --no-lock                  # 快速切换到不锁屏模式
  sudo mac-clamshell on                            # 快速切回默认合盖锁屏模式
  sudo mac-clamshell on --battery-min 30           # 电池 >= 30% 时也保持合盖不睡
  mac-clamshell status
  sudo mac-clamshell off
EOF
}

die() {
    echo "错误: $*" >&2
    exit 1
}

require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die "此命令需要管理员权限，请使用 sudo 运行。"
    fi
}

resolve_target_user() {
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        TARGET_USER="${SUDO_USER}"
    else
        TARGET_USER="$(stat -f%Su /dev/console 2>/dev/null || true)"
    fi
    if [[ -z "${TARGET_USER:-}" || "${TARGET_USER}" == "root" ]]; then
        die "无法确定当前登录的桌面用户，请在普通用户终端中使用 sudo 运行。"
    fi
    TARGET_UID="$(id -u "${TARGET_USER}")"
    TARGET_GID="$(id -g "${TARGET_USER}")"
    TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
    if [[ -z "${TARGET_HOME}" ]]; then
        TARGET_HOME="/Users/${TARGET_USER}"
    fi
    LOCK_PLIST="${TARGET_HOME}/Library/LaunchAgents/${LOCK_LABEL}.plist"
    LOCK_LOG="${TARGET_HOME}/Library/Logs/mac-clamshell-lock.log"
}

emit_swift_source() {
    cat <<'SWIFT_EOF'
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.ps

private typealias SACLockScreenImmediateFunc = @convention(c) () -> Void

private func logLine(_ message: String) {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone.current
    let ts = formatter.string(from: Date())
    fputs("[\(ts)] \(message)\n", stdout)
    fflush(stdout)
}

private func findRootDomain() -> io_service_t {
    return IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
}

private func readRootDomainBool(_ service: io_service_t, key: String) -> Bool? {
    guard let prop = IORegistryEntryCreateCFProperty(
        service,
        key as CFString,
        kCFAllocatorDefault,
        0
    ) else {
        return nil
    }
    return (prop.takeRetainedValue() as? NSNumber)?.boolValue
}

private struct PowerSnapshot {
    let onAC: Bool
    let sourceName: String
    let batteryPercent: Int?
}

private func readPowerSnapshot() -> PowerSnapshot {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
        return PowerSnapshot(onAC: false, sourceName: "Unknown", batteryPercent: nil)
    }
    let sourceType = (IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String?) ?? "Unknown"
    let onAC = (sourceType == kIOPSACPowerValue)

    var batteryPercent: Int? = nil
    if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
        for item in list {
            guard let desc = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let type = desc[kIOPSTypeKey as String] as? String,
               type != kIOPSInternalBatteryType {
                continue
            }
            if let current = desc[kIOPSCurrentCapacityKey as String] as? Int,
               let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
               maxCap > 0 {
                batteryPercent = Int((Double(current) / Double(maxCap) * 100.0).rounded())
                break
            }
        }
    }

    return PowerSnapshot(onAC: onAC, sourceName: sourceType, batteryPercent: batteryPercent)
}

private func hasExternalDisplay() -> Bool {
    var displayCount: UInt32 = 0
    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    let err = CGGetOnlineDisplayList(UInt32(displays.count), &displays, &displayCount)
    guard err == .success else {
        return false
    }
    for idx in 0..<Int(displayCount) {
        if CGDisplayIsBuiltin(displays[idx]) == 0 {
            return true
        }
    }
    return false
}

private func describeDisplays() -> String {
    var displayCount: UInt32 = 0
    var displays = [CGDirectDisplayID](repeating: 0, count: 16)
    let err = CGGetOnlineDisplayList(UInt32(displays.count), &displays, &displayCount)
    guard err == .success else {
        return "unavailable(\(err.rawValue))"
    }
    let items = (0..<Int(displayCount)).map { idx -> String in
        let id = displays[idx]
        let kind = CGDisplayIsBuiltin(id) != 0 ? "builtin" : "external"
        return "\(id)(\(kind))"
    }
    return items.isEmpty ? "none" : items.joined(separator: ", ")
}

private func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
          let locked = (dict["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue else {
        return false
    }
    return locked
}

private func resolveLockScreenFunc() -> SACLockScreenImmediateFunc? {
    guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
          let sym = dlsym(handle, "SACLockScreenImmediate") else {
        return nil
    }
    return unsafeBitCast(sym, to: SACLockScreenImmediateFunc.self)
}

private func setDisableSleep(_ disable: Bool) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = ["-a", "disablesleep", disable ? "1" : "0"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errData = pipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            logLine("ERROR: pmset -a disablesleep \(disable ? 1 : 0) exited with \(process.terminationStatus): \(errText)")
            return false
        }
        return true
    } catch {
        logLine("ERROR: Failed to launch pmset: \(error)")
        return false
    }
}

private final class PowerDaemon {
    private let rootDomain: io_service_t
    private let batteryMin: Int?
    private var pendingReenableWorkItem: DispatchWorkItem?

    init?(batteryMin: Int?) {
        let service = findRootDomain()
        guard service != IO_OBJECT_NULL else {
            logLine("ERROR: Failed to find IOPMrootDomain.")
            return nil
        }
        self.rootDomain = service
        self.batteryMin = batteryMin
    }

    deinit {
        IOObjectRelease(rootDomain)
    }

    private func shouldDisableSleep(for snap: PowerSnapshot) -> Bool {
        if snap.onAC {
            return true
        }
        if let minPct = batteryMin, let pct = snap.batteryPercent {
            return pct >= minPct
        }
        return false
    }

    func evaluate(immediate: Bool) {
        let snap = readPowerSnapshot()
        let desired = shouldDisableSleep(for: snap)
        let current = readRootDomainBool(rootDomain, key: "SleepDisabled")
        let pctStr = snap.batteryPercent.map { "\($0)%" } ?? "N/A"

        if desired {
            pendingReenableWorkItem?.cancel()
            pendingReenableWorkItem = nil
            if current != true {
                logLine("Power=\(snap.sourceName) (battery=\(pctStr)) -> enabling SleepDisabled=1")
                _ = setDisableSleep(true)
            }
        } else {
            if immediate {
                pendingReenableWorkItem?.cancel()
                pendingReenableWorkItem = nil
                if current != false {
                    logLine("Power=\(snap.sourceName) (battery=\(pctStr)) -> restoring SleepDisabled=0")
                    _ = setDisableSleep(false)
                }
            } else {
                // 2-second debounce on unplugging to ignore brief USB-C PD renegotiation
                if pendingReenableWorkItem != nil {
                    return
                }
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingReenableWorkItem = nil
                    let latest = readPowerSnapshot()
                    let latestDesired = self.shouldDisableSleep(for: latest)
                    let latestCurrent = readRootDomainBool(self.rootDomain, key: "SleepDisabled")
                    let latestPct = latest.batteryPercent.map { "\($0)%" } ?? "N/A"
                    if !latestDesired && latestCurrent != false {
                        logLine("Power=\(latest.sourceName) (battery=\(latestPct)) confirmed -> restoring SleepDisabled=0")
                        _ = setDisableSleep(false)
                    }
                }
                pendingReenableWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
            }
        }
    }

    func run() -> Never {
        let policyDesc = batteryMin.map { "AC or Battery >= \($0)%" } ?? "AC only"
        let snap = readPowerSnapshot()
        let pctStr = snap.batteryPercent.map { "\($0)%" } ?? "N/A"
        logLine("power-daemon started. policy=[\(policyDesc)] initialPower=\(snap.sourceName) battery=\(pctStr)")
        evaluate(immediate: true)

        let refCon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let daemon = Unmanaged<PowerDaemon>.fromOpaque(context).takeUnretainedValue()
            daemon.evaluate(immediate: false)
        }

        guard let runLoopSource = IOPSNotificationCreateRunLoopSource(callback, refCon)?.takeRetainedValue() else {
            logLine("ERROR: IOPSNotificationCreateRunLoopSource failed.")
            exit(1)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
        CFRunLoopRun()
        exit(0)
    }
}

private final class LidLockAgent {
    private let rootDomain: io_service_t
    private let notifyPort: IONotificationPortRef
    private var notification: io_object_t = 0
    private let lockScreenFunc: SACLockScreenImmediateFunc
    private let alwaysLock: Bool
    private var wasClosed: Bool

    init?(alwaysLock: Bool) {
        let service = findRootDomain()
        guard service != IO_OBJECT_NULL else {
            logLine("ERROR: Failed to find IOPMrootDomain.")
            return nil
        }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            IOObjectRelease(service)
            logLine("ERROR: Failed to create IONotificationPort.")
            return nil
        }
        guard let lockFn = resolveLockScreenFunc() else {
            IONotificationPortDestroy(port)
            IOObjectRelease(service)
            logLine("ERROR: Failed to resolve SACLockScreenImmediate.")
            return nil
        }
        self.rootDomain = service
        self.notifyPort = port
        self.lockScreenFunc = lockFn
        self.alwaysLock = alwaysLock
        self.wasClosed = readRootDomainBool(service, key: "AppleClamshellState") ?? false
    }

    deinit {
        if notification != 0 {
            IOObjectRelease(notification)
        }
        IONotificationPortDestroy(notifyPort)
        IOObjectRelease(rootDomain)
    }

    private func handleInterest(messageType: natural_t) {
        guard let isClosed = readRootDomainBool(rootDomain, key: "AppleClamshellState") else {
            return
        }
        if isClosed == wasClosed {
            return
        }
        wasClosed = isClosed

        if isClosed {
            let displays = describeDisplays()
            if !alwaysLock && hasExternalDisplay() {
                logLine("Lid closed (msg=0x\(String(messageType, radix: 16))). External display present [\(displays)]; skipping lock.")
            } else if isScreenLocked() {
                logLine("Lid closed (msg=0x\(String(messageType, radix: 16))). Screen already locked.")
            } else {
                logLine("Lid closed (msg=0x\(String(messageType, radix: 16))). Locking screen (displays=[\(displays)]).")
                lockScreenFunc()
            }
        } else {
            logLine("Lid opened (msg=0x\(String(messageType, radix: 16))).")
        }
    }

    func run() -> Never {
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refCon, _, messageType, _ in
            guard let refCon else { return }
            let agent = Unmanaged<LidLockAgent>.fromOpaque(refCon).takeUnretainedValue()
            agent.handleInterest(messageType: messageType)
        }

        let kr = IOServiceAddInterestNotification(
            notifyPort,
            rootDomain,
            kIOGeneralInterest,
            callback,
            refCon,
            &notification
        )
        guard kr == KERN_SUCCESS else {
            logLine("ERROR: IOServiceAddInterestNotification failed (\(kr)).")
            exit(1)
        }

        let runLoopSource = IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        logLine("lid-agent started. alwaysLock=\(alwaysLock) initialClamshellClosed=\(wasClosed) displays=[\(describeDisplays())]")
        CFRunLoopRun()
        exit(0)
    }
}

private func printStatus() {
    let service = findRootDomain()
    defer {
        if service != IO_OBJECT_NULL {
            IOObjectRelease(service)
        }
    }
    let snap = readPowerSnapshot()
    let sleepDisabled = service != IO_OBJECT_NULL ? readRootDomainBool(service, key: "SleepDisabled") : nil
    let clamshellClosed = service != IO_OBJECT_NULL ? readRootDomainBool(service, key: "AppleClamshellState") : nil
    let displays = describeDisplays()
    let ext = hasExternalDisplay()
    let locked = isScreenLocked()
    let lockSym = resolveLockScreenFunc() != nil
    let pctStr = snap.batteryPercent.map { "\($0)%" } ?? "N/A"

    print("powerSource:      \(snap.sourceName) (battery: \(pctStr))")
    print("sleepDisabled:    \(sleepDisabled.map(String.init) ?? "unknown")")
    print("clamshellClosed:  \(clamshellClosed.map(String.init) ?? "unknown")")
    print("displays:         [\(displays)] (externalDisplay=\(ext))")
    print("screenLocked:     \(locked)")
    print("lockAPIReady:     \(lockSym)")
}

let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--status") {
    printStatus()
    exit(0)
}

if args.contains("--power-daemon") {
    var batteryMin: Int? = nil
    if let idx = args.firstIndex(of: "--battery-min"), idx + 1 < args.count {
        if let val = Int(args[idx + 1]), (1...99).contains(val) {
            batteryMin = val
        } else {
            logLine("ERROR: --battery-min must be an integer between 1 and 99.")
            exit(2)
        }
    }
    guard let daemon = PowerDaemon(batteryMin: batteryMin) else {
        exit(1)
    }
    daemon.run()
}

if args.contains("--lid-agent") {
    let alwaysLock = args.contains("--always-lock")
    guard let agent = LidLockAgent(alwaysLock: alwaysLock) else {
        exit(1)
    }
    agent.run()
}

fputs("Usage: mac-clamshell-d [--power-daemon [--battery-min N] | --lid-agent [--always-lock] | --status]\n", stderr)
exit(2)
SWIFT_EOF
}

compile_binary() {
    local output_bin="$1"
    command -v swiftc >/dev/null 2>&1 || die "未找到 swiftc，请先安装 Xcode Command Line Tools（xcode-select --install）。"

    local tmp_dir
    tmp_dir="$(mktemp -d /tmp/mac-clamshell.XXXXXX)"
    trap 'rm -rf "${tmp_dir:-}"' RETURN

    emit_swift_source > "${tmp_dir}/main.swift"
    echo "正在编译原生守护程序..."
    swiftc -O \
        -framework IOKit \
        -framework CoreGraphics \
        -framework Foundation \
        "${tmp_dir}/main.swift" \
        -o "${tmp_dir}/mac-clamshell-d"

    mkdir -p "$(dirname "${output_bin}")"
    install -m 755 -o root -g wheel "${tmp_dir}/mac-clamshell-d" "${output_bin}"
}

write_power_plist() {
    local battery_min="${1:-}"
    {
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${POWER_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DAEMON_BIN}</string>
        <string>--power-daemon</string>
EOF
        if [[ -n "${battery_min}" ]]; then
            printf '        <string>--battery-min</string>\n        <string>%s</string>\n' "${battery_min}"
        fi
        cat <<EOF
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${POWER_LOG}</string>
    <key>StandardErrorPath</key>
    <string>${POWER_LOG}</string>
    <key>ProcessType</key>
    <string>Standard</string>
</dict>
</plist>
EOF
    } > "${POWER_PLIST}"
    chown root:wheel "${POWER_PLIST}"
    chmod 644 "${POWER_PLIST}"
}

write_lock_plist() {
    local always_lock="${1:-0}"
    mkdir -p "$(dirname "${LOCK_PLIST}")" "$(dirname "${LOCK_LOG}")"
    {
        cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LOCK_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${DAEMON_BIN}</string>
        <string>--lid-agent</string>
EOF
        if [[ "${always_lock}" == "1" ]]; then
            printf '        <string>--always-lock</string>\n'
        fi
        cat <<EOF
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>LimitLoadToSessionType</key>
    <array>
        <string>Aqua</string>
    </array>
    <key>StandardOutPath</key>
    <string>${LOCK_LOG}</string>
    <key>StandardErrorPath</key>
    <string>${LOCK_LOG}</string>
    <key>ProcessType</key>
    <string>Standard</string>
</dict>
</plist>
EOF
    } > "${LOCK_PLIST}"
    chown "${TARGET_USER}:${TARGET_GID}" "${LOCK_PLIST}"
    chmod 644 "${LOCK_PLIST}"
}

cleanup_legacy_lid_lockd() {
    local legacy_plist="${TARGET_HOME}/Library/LaunchAgents/${LEGACY_LOCK_LABEL}.plist"
    if launchctl print "gui/${TARGET_UID}/${LEGACY_LOCK_LABEL}" >/dev/null 2>&1; then
        echo "检测到旧版 ${LEGACY_LOCK_LABEL}，正在迁移并停止..."
        launchctl bootout "gui/${TARGET_UID}/${LEGACY_LOCK_LABEL}" 2>/dev/null || true
    fi
    if [[ -f "${legacy_plist}" ]]; then
        rm -f "${legacy_plist}"
    fi
}

cmd_install() {
    local subcmd="${1:-install}"
    shift || true

    require_root
    resolve_target_user

    local battery_min=""
    local always_lock="0"
    local no_lock="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --battery-min)
                shift
                [[ $# -gt 0 ]] || die "--battery-min 缺少参数（1-99）"
                [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 99 )) || die "--battery-min 必须是 1-99 的整数"
                battery_min="$1"
                ;;
            --no-lock)
                no_lock="1"
                ;;
            --always-lock)
                always_lock="1"
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "未知参数: $1"
                ;;
        esac
        shift
    done

    if [[ "${no_lock}" == "1" && "${always_lock}" == "1" ]]; then
        die "--no-lock 与 --always-lock 不能同时使用。"
    fi

    # Stop existing services first
    launchctl bootout "system/${POWER_LABEL}" 2>/dev/null || true
    launchctl bootout "gui/${TARGET_UID}/${LOCK_LABEL}" 2>/dev/null || true
    cleanup_legacy_lid_lockd

    local self_path=""
    if [[ -f "$0" ]] && grep -q 'POWER_LABEL="com.user.mac-clamshell.power"' "$0" 2>/dev/null; then
        self_path="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    fi

    if [[ "${subcmd}" == "install" || ! -x "${DAEMON_BIN}" || -z "${self_path}" || "${self_path}" -nt "${DAEMON_BIN}" ]]; then
        compile_binary "${DAEMON_BIN}"
    fi

    # Install CLI script itself into /usr/local/bin/mac-clamshell
    mkdir -p "${BIN_DIR}"
    if [[ -n "${self_path}" ]]; then
        if [[ "${self_path}" != "${CLI_PATH}" ]]; then
            install -m 755 -o root -g wheel "${self_path}" "${CLI_PATH}"
        fi
    else
        local tmp_cli
        tmp_cli="$(mktemp /tmp/mac-clamshell-cli.XXXXXX)"
        curl -fsSL "${SCRIPT_RAW_URL}" -o "${tmp_cli}"
        install -m 755 -o root -g wheel "${tmp_cli}" "${CLI_PATH}"
        rm -f "${tmp_cli}"
    fi

    write_power_plist "${battery_min}"
    plutil -lint "${POWER_PLIST}" >/dev/null

    echo "正在启动电源感知守护进程 (${POWER_LABEL})..."
    launchctl bootstrap system "${POWER_PLIST}"

    if [[ "${no_lock}" == "1" ]]; then
        rm -f "${LOCK_PLIST}"
        echo "已启用不锁屏模式（--no-lock）：合盖将保持不睡眠且不锁屏。"
    else
        write_lock_plist "${always_lock}"
        plutil -lint "${LOCK_PLIST}" >/dev/null
        echo "正在启动合盖锁屏代理 (${LOCK_LABEL})..."
        launchctl bootstrap "gui/${TARGET_UID}" "${LOCK_PLIST}"
    fi

    sleep 1
    echo ""
    echo "配置并启动完成！"
    cmd_status
}

cmd_off() {
    require_root
    resolve_target_user

    echo "正在停止后台服务..."
    launchctl bootout "system/${POWER_LABEL}" 2>/dev/null || true
    launchctl bootout "gui/${TARGET_UID}/${LOCK_LABEL}" 2>/dev/null || true
    cleanup_legacy_lid_lockd

    echo "正在恢复系统正常睡眠 (pmset -a disablesleep 0)..."
    /usr/bin/pmset -a disablesleep 0
    echo "已停用。后续如需重新开启，运行: sudo mac-clamshell on"
}

cmd_uninstall() {
    require_root
    resolve_target_user

    echo "正在停止并卸载 mac-clamshell..."
    launchctl bootout "system/${POWER_LABEL}" 2>/dev/null || true
    launchctl bootout "gui/${TARGET_UID}/${LOCK_LABEL}" 2>/dev/null || true
    cleanup_legacy_lid_lockd

    rm -f "${POWER_PLIST}" "${LOCK_PLIST}" "${DAEMON_BIN}" "${CLI_PATH}"
    /usr/bin/pmset -a disablesleep 0

    echo "已彻底卸载并恢复系统正常睡眠（disablesleep 0）。"
    echo "日志文件如需清理可手动删除: ${POWER_LOG} 和 ${LOCK_LOG}"
}

cmd_status() {
    local uid user home lock_log lock_plist power_running=0
    if [[ "$(id -u)" -eq 0 ]]; then
        resolve_target_user
        uid="${TARGET_UID}"
        user="${TARGET_USER}"
        home="${TARGET_HOME}"
        lock_log="${LOCK_LOG}"
    else
        uid="$(id -u)"
        user="$(id -un)"
        home="${HOME}"
        lock_log="${HOME}/Library/Logs/mac-clamshell-lock.log"
    fi
    lock_plist="${home}/Library/LaunchAgents/${LOCK_LABEL}.plist"

    echo "=== 服务状态 ==="
    if launchctl print "system/${POWER_LABEL}" >/dev/null 2>&1; then
        power_running=1
        echo "电源守护 (${POWER_LABEL}): 运行中"
    else
        echo "电源守护 (${POWER_LABEL}): 未运行"
    fi
    if launchctl print "gui/${uid}/${LOCK_LABEL}" >/dev/null 2>&1; then
        if [[ -f "${lock_plist}" ]] && grep -q -- "--always-lock" "${lock_plist}" 2>/dev/null; then
            echo "锁屏代理 (${LOCK_LABEL}): 运行中 [一律锁屏] (user=${user}, uid=${uid})"
        else
            echo "锁屏代理 (${LOCK_LABEL}): 运行中 [默认：无外接屏时合盖锁屏] (user=${user}, uid=${uid})"
        fi
    elif [[ "${power_running}" -eq 1 && ! -f "${lock_plist}" ]]; then
        echo "锁屏代理 (${LOCK_LABEL}): 已关闭（当前为 --no-lock 不锁屏模式）"
    else
        echo "锁屏代理 (${LOCK_LABEL}): 未运行"
    fi

    echo ""
    echo "=== 当前硬件与电源状态 ==="
    if [[ -x "${DAEMON_BIN}" ]]; then
        if [[ "$(id -u)" -eq 0 ]]; then
            launchctl asuser "${uid}" "${DAEMON_BIN}" --status 2>/dev/null || "${DAEMON_BIN}" --status
        else
            "${DAEMON_BIN}" --status
        fi
    else
        echo "(尚未安装 ${DAEMON_BIN})"
        pmset -g | grep -E "SleepDisabled|sleep " || true
    fi

    if [[ -f "${POWER_LOG}" ]]; then
        echo ""
        echo "=== 最近电源日志 (${POWER_LOG}) ==="
        tail -n 5 "${POWER_LOG}"
    fi
    if [[ -f "${lock_log}" ]]; then
        echo ""
        echo "=== 最近锁屏日志 (${lock_log}) ==="
        tail -n 5 "${lock_log}"
    fi
}

# Helper for testing compilation locally without root
cmd_test_build() {
    local out="${1:-/tmp/mac-clamshell-d-test}"
    local tmp_dir
    tmp_dir="$(mktemp -d /tmp/mac-clamshell-test.XXXXXX)"
    trap 'rm -rf "${tmp_dir:-}"' RETURN
    emit_swift_source > "${tmp_dir}/main.swift"
    swiftc -O \
        -framework IOKit \
        -framework CoreGraphics \
        -framework Foundation \
        "${tmp_dir}/main.swift" \
        -o "${out}"
    echo "Compiled test binary: ${out}"
}

main() {
    local subcmd="${1:-}"
    case "${subcmd}" in
        install|on)
            shift
            cmd_install "${subcmd}" "$@"
            ;;
        off)
            cmd_off
            ;;
        status)
            cmd_status
            ;;
        uninstall)
            cmd_uninstall
            ;;
        --test-build)
            shift
            cmd_test_build "$@"
            ;;
        -h|--help|"")
            usage
            ;;
        *)
            die "未知子命令: ${subcmd}（运行 $0 --help 查看用法）"
            ;;
    esac
}

main "$@"
