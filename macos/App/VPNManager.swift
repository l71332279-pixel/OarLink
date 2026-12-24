import AppKit
import CryptoKit
import Darwin
import Foundation
import Network
import Security
import ServiceManagement
import SwiftUI

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case disconnecting
    case failed(String)

    var isBusy: Bool {
        self == .connecting || self == .disconnecting
    }

    var isConnected: Bool {
        self == .connected
    }
}

enum AppTab {
    case home
    case settings
    case logs
}

private final class CertFingerprintProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var connection: NWConnection?

    // Retain probe via completion/state until finish() runs, then nil out all handlers to break any cycle.
    func fetch(host: String, port: UInt16, timeoutSeconds: TimeInterval = 6, completion: @escaping @Sendable (String?) -> Void) {
        let tlsOpts = NWProtocolTLS.Options()
        let secOpts = tlsOpts.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
        // Include legacy RSA-AES256-SHA / AES128-SHA cipher suites used by H3C SSL VPN gateways
        if let cs256 = tls_ciphersuite_t(rawValue: 0x0035) {
            sec_protocol_options_append_tls_ciphersuite(secOpts, cs256)
        }
        if let cs128 = tls_ciphersuite_t(rawValue: 0x002f) {
            sec_protocol_options_append_tls_ciphersuite(secOpts, cs128)
        }

        let queue = DispatchQueue(label: "com.oarlink.certprobe")
        sec_protocol_options_set_verify_block(secOpts, { _, trust, verifyComplete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            var hex: String?
            if let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
               let leaf = chain.first {
                let der = SecCertificateCopyData(leaf) as Data
                hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            }
            // Reject after reading leaf certificate — zero HTTP data is transmitted.
            verifyComplete(false)
            self.finish(with: hex, completion: completion)
        }, queue)

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(nil)
            return
        }
        let params = NWParameters(tls: tlsOpts, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                self.finish(with: nil, completion: completion)
            case .waiting(let err):
                if case .posix(let code) = err, code == .ECONNREFUSED {
                    self.finish(with: nil, completion: completion)
                }
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
            self?.finish(with: nil, completion: completion)
        }
        conn.start(queue: queue)
    }

    private func finish(with hex: String?, completion: @escaping @Sendable (String?) -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let conn = connection
        connection = nil
        lock.unlock()
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        completion(hex)
    }
}

@MainActor
final class VPNManager: ObservableObject {
    nonisolated static let helperPath = "/Library/PrivilegedHelperTools/oarlink-helper"
    nonisolated static let inodePath = "/Library/PrivilegedHelperTools/oarlink-inode"
    nonisolated static let sudoersPath = "/etc/sudoers.d/oarlink"
    nonisolated static let persistentDNSStatePath = "/Library/Application Support/OarLink/dns.state"
    nonisolated static let legacyDNSStatePath = "/var/run/oarlink/dns.state"

    @Published var state: ConnectionState = .disconnected
    @Published var helperReady: Bool = false
    @Published var helperNeedsUpdate: Bool = false
    @Published var assignedIP: String = ""
    @Published var interfaceName: String = ""
    @Published var routes: [String] = []
    @Published var connectedAt: Date?
    @Published var logs: [String] = []
    @Published var onDirectLAN: Bool = false
    @Published var launchAtLogin: Bool = false
    @Published var hasSavedPassword: Bool = false
    @Published var activeDNSLabel: String = ""
    @Published var notice: String = ""
    @Published var activeTab: AppTab = .home
    @Published var editingCredentials: Bool = false
    @Published var showPasswordText: Bool = false
    @Published var passwordDraft: String = ""
    @Published var fetchingCert: Bool = false

    // Generic empty defaults — user configures their own H3C SSL VPN gateway
    @AppStorage("gateway") var gateway: String = ""
    @AppStorage("serverCert") var serverCert: String = ""
    @AppStorage("username") var username: String = ""
    @AppStorage("autoDNS") var autoDNS: Bool = false
    @AppStorage("dnsServers") var dnsServers: String = ""
    @AppStorage("directLanPrefix") var directLanPrefix: String = ""

    private var process: Process?
    private var activeCertProbe: CertFingerprintProbe?
    nonisolated(unsafe) private var terminationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?

    private static let logTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    nonisolated private static let bundledHelperSHA256: String? = {
        guard let url = Bundle.main.url(forResource: "oarlink-helper", withExtension: "sh") else { return nil }
        return fileSHA256(atPath: url.path)
    }()

    init() {
        // Prevent EPIPE writes to an early-exited child stdin from terminating the GUI process.
        signal(SIGPIPE, SIG_IGN)

        refreshHelperStatus()
        refreshPasswordStatus()
        refreshNetworkContext()
        refreshLaunchAtLogin()
        syncRunningTunnelStatus(autoHealStaleDNS: true)

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.disconnectSyncForQuit()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.refreshNetworkContext()
                self.syncRunningTunnelStatus(autoHealStaleDNS: false)
            }
        }
    }

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    /// Canonicalizes browser-copied URLs (e.g. `HTTPS://HOST:2001/svpn/index.cgi`) to `https://host:2001`.
    var normalizedGateway: String {
        let raw = gateway.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: raw),
              comps.scheme?.lowercased() == "https",
              comps.user == nil,
              comps.password == nil,
              let host = comps.host?.lowercased(),
              !host.isEmpty,
              host.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            return raw
        }
        if let port = comps.port {
            guard (1...65535).contains(port) else { return raw }
            return "https://\(host):\(port)"
        }
        return "https://\(host)"
    }

    /// Accepts raw hex, colon-separated (`OpenSSL`), space-separated (`macOS Keychain`), or dash-separated fingerprints.
    var normalizedCert: String {
        var raw = serverCert.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let eqIdx = raw.lastIndex(of: "=") {
            raw = String(raw[raw.index(after: eqIdx)...])
        }
        return raw
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
    }

    var isConfigured: Bool {
        let gw = normalizedGateway
        guard gw.range(of: #"^https://[A-Za-z0-9._-]+(:[0-9]{1,5})?$"#, options: .regularExpression) != nil,
              let comps = URLComponents(string: gw),
              comps.port == nil || (1...65535).contains(comps.port!) else {
            return false
        }
        let cert = normalizedCert
        return cert.count == 64 && cert.allSatisfy({ $0.isHexDigit })
    }

    func refreshHelperStatus() {
        let fm = FileManager.default
        let filesPresent = fm.isExecutableFile(atPath: Self.helperPath)
            && fm.isExecutableFile(atPath: Self.inodePath)
            && fm.fileExists(atPath: Self.sudoersPath)
        helperReady = filesPresent
        if filesPresent, let bundledSHA = Self.bundledHelperSHA256,
           let installedSHA = Self.fileSHA256(atPath: Self.helperPath) {
            helperNeedsUpdate = (bundledSHA != installedSHA)
        } else {
            helperNeedsUpdate = false
        }
    }

    func refreshPasswordStatus() {
        hasSavedPassword = KeychainHelper.hasPassword(account: username)
    }

    func savePassword(_ password: String) -> Bool {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else { return false }
        username = trimmedUser
        let ok = KeychainHelper.savePassword(password, account: trimmedUser)
        refreshPasswordStatus()
        if ok {
            appendLog("凭据已保存到钥匙串（账号：\(trimmedUser)）")
        } else {
            appendLog("钥匙串写入失败（账号：\(trimmedUser)）")
        }
        return ok
    }

    func clearSavedPassword() {
        KeychainHelper.deletePassword(account: username)
        refreshPasswordStatus()
        editingCredentials = true
        appendLog("已清除已存密码")
    }

    func refreshNetworkContext() {
        let prefix = directLanPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else {
            onDirectLAN = false
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let ip = Self.currentLocalIPv4()
            let direct = ip?.hasPrefix(prefix) == true
            DispatchQueue.main.async {
                self.onDirectLAN = direct
            }
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            notice = "开机自启设置失败：\(error.localizedDescription)"
            refreshLaunchAtLogin()
        }
    }

    func fetchGatewayFingerprint() {
        guard !fetchingCert else { return }
        let gw = normalizedGateway
        guard gw.range(of: #"^https://[A-Za-z0-9._-]+(:[0-9]{1,5})?$"#, options: .regularExpression) != nil,
              let comps = URLComponents(string: gw),
              let host = comps.host else {
            notice = "请先填写有效的 https:// 网关地址"
            return
        }
        let portNum = comps.port ?? 443
        guard (1...65535).contains(portNum) else {
            notice = "端口号无效"
            return
        }
        gateway = gw
        fetchingCert = true
        notice = ""
        let probe = CertFingerprintProbe()
        activeCertProbe = probe
        probe.fetch(host: host, port: UInt16(portNum)) { [weak self] hex in
            Task { @MainActor in
                guard let self else { return }
                self.activeCertProbe = nil
                self.fetchingCert = false
                if let hex, hex.count == 64 {
                    self.serverCert = hex
                    self.notice = "已获取指纹，请核对后使用"
                    self.appendLog("已读取网关证书指纹：\(hex.prefix(12))…")
                } else {
                    self.notice = self.onDirectLAN ? "已在直连网段，无法直探公网口" : "读取指纹超时或失败，请检查网络"
                }
            }
        }
    }

    func syncRunningTunnelStatus(autoHealStaleDNS: Bool) {
        guard helperReady, process == nil else { return }
        DispatchQueue.global(qos: .utility).async {
            let res = Self.runCommand("/usr/bin/sudo", ["-n", Self.helperPath, "status"], captureStderr: true)
            let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let errLower = res.stderr.lowercased()
            let sudoInvalid = res.status != 0 && (errLower.contains("password is required") || errLower.contains("not allowed"))

            let didHealDNS: Bool
            if !sudoInvalid && !out.hasPrefix("running:") && autoHealStaleDNS {
                let fm = FileManager.default
                if fm.fileExists(atPath: Self.persistentDNSStatePath) || fm.fileExists(atPath: Self.legacyDNSStatePath) {
                    let heal = Self.runCommand("/usr/bin/sudo", ["-n", Self.helperPath, "restore-dns"])
                    didHealDNS = (heal.status == 0)
                } else {
                    didHealDNS = false
                }
            } else {
                didHealDNS = false
            }

            DispatchQueue.main.async {
                if sudoInvalid {
                    self.helperReady = false
                    return
                }
                if didHealDNS {
                    self.appendLog("已自动恢复上次残留的 DNS 配置")
                }
                if out.hasPrefix("running:") {
                    self.loadSessionInfoIfAvailable()
                    if self.state != .connected {
                        self.state = .connected
                        self.appendLog("检测到运行中的隧道 (\(out))")
                    }
                    if self.connectedAt == nil {
                        self.connectedAt = Date()
                    }
                } else if self.state == .connected && self.process == nil {
                    self.state = .disconnected
                    self.resetSessionInfo()
                }
            }
        }
    }

    private func loadSessionInfoIfAvailable() {
        let path = "/var/run/oarlink/session.info"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        for line in text.components(separatedBy: "\n") {
            guard let idx = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<idx])
            let val = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            switch key {
            case "IF": interfaceName = val
            case "IP": assignedIP = val
            case "ROUTES":
                routes = val.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            case "DNS":
                activeDNSLabel = val.replacingOccurrences(of: ",", with: " · ")
            case "STARTED_AT":
                if let ts = TimeInterval(val) { connectedAt = Date(timeIntervalSince1970: ts) }
            default: break
            }
        }
    }

    func installHelper() {
        notice = ""
        guard let resURL = Bundle.main.resourceURL else {
            notice = "缺少内置 helper 资源"
            return
        }
        let installer = resURL.appendingPathComponent("install-helper.sh").path
        let currentUser = NSUserName()
        let cmd = "/bin/bash '\(installer.replacingOccurrences(of: "'", with: "'\\''"))' '\(currentUser.replacingOccurrences(of: "'", with: "'\\''"))'"
        let escapedCmd = cmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = "do shell script \"\(escapedCmd)\" with administrator privileges with prompt \"OarLink 需要一次性安装或更新免密连接组件，之后连接无需再输入开机密码。\""

        appendLog("请求管理员授权安装/更新组件…")
        DispatchQueue.global(qos: .userInitiated).async {
            var errorDict: NSDictionary?
            let script = NSAppleScript(source: scriptSource)
            let result = script?.executeAndReturnError(&errorDict)
            let errMsg: String? = errorDict.map { ($0[NSAppleScript.errorMessage] as? String) ?? "已取消授权" }
            let okMsg: String = result?.stringValue ?? "OK: helper 已安装"
            DispatchQueue.main.async {
                if let errMsg {
                    self.notice = errMsg
                    self.appendLog("授权未完成：\(errMsg)")
                } else {
                    self.refreshHelperStatus()
                    self.notice = self.helperReady ? "免密组件已就绪" : "状态校验失败"
                    self.appendLog(okMsg)
                }
            }
        }
    }

    func connectWithDraftIfNeeded() {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !passwordDraft.isEmpty {
            guard !trimmedUser.isEmpty, !trimmedUser.hasPrefix("-") else {
                editingCredentials = true
                state = .failed("请输入有效的 VPN 账号")
                return
            }
            guard savePassword(passwordDraft) else {
                editingCredentials = true
                state = .failed("钥匙串保存失败，请检查钥匙串权限")
                return
            }
            passwordDraft = ""
            showPasswordText = false
            editingCredentials = false
        }
        connect()
    }

    func toggleConnection() {
        switch state {
        case .connected, .connecting:
            disconnect()
        case .disconnected, .failed:
            connectWithDraftIfNeeded()
        case .disconnecting:
            break
        }
    }

    func connect() {
        guard !state.isBusy, !state.isConnected else { return }
        refreshHelperStatus()
        refreshNetworkContext()

        guard helperReady else {
            state = .failed("请先完成一次性授权")
            return
        }
        guard isConfigured else {
            activeTab = .settings
            notice = "请先填写有效的 https:// 网关并获取 64 位证书指纹"
            return
        }

        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, user.count <= 128, !user.hasPrefix("-"),
              !user.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            editingCredentials = true
            state = .failed("请输入有效的 VPN 账号")
            return
        }

        let effectiveDNS: String
        switch parseEffectiveDNS() {
        case .success(let csv):
            effectiveDNS = csv
        case .failure(let err):
            state = .failed(err.message)
            return
        }

        guard let password = KeychainHelper.loadPassword(account: user), !password.isEmpty else {
            editingCredentials = true
            if hasSavedPassword {
                state = .failed("未获钥匙串读取授权，请点「始终允许」或重输密码")
            } else {
                state = .failed("请输入并保存 VPN 密码")
            }
            return
        }
        guard password.count <= 4000 else {
            editingCredentials = true
            state = .failed("密码长度超出限制")
            return
        }

        let gw = normalizedGateway
        let cert = normalizedCert
        gateway = gw
        serverCert = cert
        username = user

        resetSessionInfo()
        notice = ""
        state = .connecting
        appendLog("开始连接 \(gw)（账号：\(user)）…")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", Self.helperPath, "connect", gw, cert, user, effectiveDNS]

        let stdinPipe = Pipe()
        let outputPipe = Pipe()
        p.standardInput = stdinPipe
        p.standardOutput = outputPipe
        p.standardError = outputPipe

        do {
            try p.run()
            self.process = p
        } catch {
            try? outputPipe.fileHandleForReading.close()
            try? outputPipe.fileHandleForWriting.close()
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            self.process = nil
            state = .failed("启动失败：\(error.localizedDescription)")
            appendLog("启动失败：\(error.localizedDescription)")
            return
        }

        if let pwdData = (password + "\n").data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: pwdData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let readHandle = outputPipe.fileHandleForReading
        let readFD = readHandle.fileDescriptor
        // Single serial POSIX read() loop: returns immediately when ANY bytes arrive (unlike
        // NSFileHandle.read(upToCount:), which blocks until the full 4096-byte buffer fills or EOF),
        // preserves multi-byte Chinese UTF-8 across chunks, and guarantees FIFO delivery on main.
        DispatchQueue(label: "com.oarlink.tunnel-io", qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            var rawBuf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = rawBuf.withUnsafeMutableBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return Darwin.read(readFD, base, ptr.count)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 {
                    break
                }
                buffer.append(contentsOf: rawBuf[0..<n])

                var lines: [String] = []
                while let nl = buffer.firstIndex(of: 0x0A) {
                    var lineBytes = buffer.subdata(in: 0..<nl)
                    buffer.removeSubrange(0...nl)
                    if lineBytes.last == 0x0D {
                        lineBytes.removeLast()
                    }
                    let str = String(decoding: lineBytes, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !str.isEmpty {
                        lines.append(str)
                    }
                }
                if !lines.isEmpty {
                    let batch = lines
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.process === p else { return }
                        for line in batch {
                            self.appendLog(line)
                            self.parseLine(line)
                        }
                    }
                }
            }

            let finalTrailingLine: String? = {
                guard !buffer.isEmpty else { return nil }
                var tail = buffer
                if tail.last == 0x0D { tail.removeLast() }
                let str = String(decoding: tail, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return str.isEmpty ? nil : str
            }()
            buffer.removeAll()
            try? readHandle.close()
            p.waitUntilExit()
            let status = p.terminationStatus

            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === p else { return }
                if let finalTrailingLine {
                    self.appendLog(finalTrailingLine)
                    self.parseLine(finalTrailingLine)
                }
                self.process = nil
                // 0 / 130 (SIGINT) / 143 (SIGTERM) or explicit .disconnecting are clean disconnects
                if self.state == .disconnecting || status == 0 || status == 130 || status == 143 {
                    self.state = .disconnected
                    self.resetSessionInfo()
                    self.appendLog("已断开连接")
                } else {
                    let friendly = self.friendlyFailureMessage()
                    self.state = .failed(friendly)
                    self.resetSessionInfo()
                    self.appendLog("进程退出（代码 \(status)）")
                }
            }
        }
    }

    func disconnect() {
        guard state != .disconnecting else { return }
        state = .disconnecting
        appendLog("正在断开并恢复 DNS…")

        let proc = process
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Self.runCommand("/usr/bin/sudo", ["-n", Self.helperPath, "disconnect"])
            if let proc, proc.isRunning { proc.terminate() }
            DispatchQueue.main.async {
                if self.process == nil && self.state == .disconnecting {
                    self.state = .disconnected
                    self.resetSessionInfo()
                }
            }
        }
    }

    private func disconnectSyncForQuit() {
        guard helperReady && (state == .connected || state == .connecting || process != nil) else { return }
        state = .disconnecting
        process = nil
        _ = Self.runCommand("/usr/bin/sudo", ["-n", Self.helperPath, "disconnect"])
    }

    private struct DNSValidationError: Error {
        let message: String
    }

    private func parseEffectiveDNS() -> Result<String, DNSValidationError> {
        guard autoDNS else { return .success("none") }
        let seps = CharacterSet(charactersIn: ",，;； \t\r\n")
        let tokens = dnsServers
            .components(separatedBy: seps)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return .success("none") }
        for ip in tokens where !Self.isValidIPv4(ip) {
            return .failure(DNSValidationError(message: "DNS 地址无效：\(ip)"))
        }
        return .success(tokens.joined(separator: ","))
    }

    nonisolated private static func isValidIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isNumber }) else { return false }
            if part.count > 1 && part.first == "0" { return false }
            guard let n = Int(part), (0...255).contains(n) else { return false }
        }
        return true
    }

    private func resetSessionInfo() {
        assignedIP = ""
        interfaceName = ""
        routes = []
        activeDNSLabel = ""
        connectedAt = nil
    }

    private func parseLine(_ line: String) {
        if line.contains("Gateway offers routes:") {
            routes = line.replacingOccurrences(of: "Gateway offers routes:", with: "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        } else if line.contains("Tunnel ready:") {
            if let range = line.range(of: #"utun\d+"#, options: .regularExpression) {
                interfaceName = String(line[range])
            }
            if let range = line.range(of: #"IP\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)"#, options: .regularExpression) {
                assignedIP = String(line[range]).replacingOccurrences(of: "IP", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            }
            state = .connected
            editingCredentials = false
            connectedAt = Date()
        } else if line.contains("[Helper] DNS 已设为:") {
            activeDNSLabel = line.replacingOccurrences(of: "[Helper] DNS 已设为:", with: "")
                .trimmingCharacters(in: .whitespaces)
        } else if line.contains("[Helper] DNS 已恢复") {
            activeDNSLabel = ""
        } else if line.contains("Tunnel lost:") || line.contains("Reconnect failed:") {
            state = .connecting
        } else if line.contains("Reconnected:") {
            if let range = line.range(of: #"utun\d+"#, options: .regularExpression) {
                interfaceName = String(line[range])
            }
            if let range = line.range(of: #"IP\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)"#, options: .regularExpression) {
                assignedIP = String(line[range]).replacingOccurrences(of: "IP", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            }
            state = .connected
        }
    }

    private func friendlyFailureMessage() -> String {
        let joined = logs.suffix(8).joined(separator: " ").lowercased()
        if joined.contains("authentication failed") {
            return "账号或密码错误"
        }
        if joined.contains("password is required") || joined.contains("not allowed") {
            helperReady = false
            return "免密授权失效，请重新点击上方立即授权"
        }
        if joined.contains("no such host") || joined.contains("failed to lookup") || joined.contains("11001") {
            return "DNS 暂未就绪，请稍后重试"
        }
        if joined.contains("deadline has elapsed") || joined.contains("timed out") || joined.contains("timeout") {
            return onDirectLAN ? "已在直连网段，无需连接" : "连接网关超时，请检查网络"
        }
        if joined.contains("dns ip 不合法") || joined.contains("dns 格式不合法") {
            return "DNS 格式无效，请检查设置"
        }
        if joined.contains("fingerprint mismatch") || joined.contains("certificate") {
            return "网关证书指纹不匹配，请在设置重新获取"
        }
        return "连接失败，请查看日志"
    }

    func appendLog(_ line: String) {
        logs.append("[\(Self.logTimeFormatter.string(from: Date()))] \(line)")
        if logs.count > 120 { logs.removeFirst(logs.count - 120) }
    }

    func copyLogs() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logs.joined(separator: "\n"), forType: .string)
    }

    nonisolated private static func fileSHA256(atPath path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func runCommand(
        _ executable: String,
        _ args: [String],
        captureStderr: Bool = false
    ) -> (status: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let outPipe = Pipe()
        p.standardOutput = outPipe
        let errPipe: Pipe? = captureStderr ? Pipe() : nil
        p.standardError = errPipe ?? FileHandle.nullDevice

        do {
            try p.run()
        } catch {
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            if let errPipe {
                try? errPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForWriting.close()
            }
            return (-1, "", error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        try? outPipe.fileHandleForReading.close()
        var errStr = ""
        if let errPipe {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            try? errPipe.fileHandleForReading.close()
            errStr = String(decoding: errData, as: UTF8.self)
        }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: outData, as: UTF8.self), errStr)
    }

    nonisolated private static func currentLocalIPv4() -> String? {
        let routeOut = runCommand("/sbin/route", ["-n", "get", "default"]).stdout
        let iface = routeOut
            .components(separatedBy: "\n")
            .first(where: { $0.contains("interface:") })?
            .components(separatedBy: ":")
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dev = (iface?.isEmpty == false) ? iface! : "en0"

        let out = runCommand("/usr/sbin/ipconfig", ["getifaddr", dev]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }
}
