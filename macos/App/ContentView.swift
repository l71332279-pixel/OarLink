import AppKit
import SwiftUI

private enum Theme {
    static let bgTop = Color(red: 0.055, green: 0.075, blue: 0.125)
    static let bgBottom = Color(red: 0.035, green: 0.048, blue: 0.085)
    static let card = Color(red: 0.095, green: 0.125, blue: 0.195)
    static let cardBorder = Color.white.opacity(0.08)
    static let fieldBg = Color.white.opacity(0.06)
    static let brandOrange = Color(red: 0.99, green: 0.46, blue: 0.12)
    static let brandAmber = Color(red: 1.0, green: 0.62, blue: 0.22)
    static let connected = Color(red: 0.06, green: 0.76, blue: 0.51)
    static let danger = Color(red: 0.95, green: 0.30, blue: 0.32)
    static let infoBlue = Color(red: 0.34, green: 0.65, blue: 1.0)
    static let textPrimary = Color.white
    static let textSecondary = Color(red: 0.60, green: 0.66, blue: 0.75)
    static let textMuted = Color(red: 0.42, green: 0.48, blue: 0.58)
}

private struct AmberSpinner: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let angle = (context.date.timeIntervalSinceReferenceDate * 360.0)
                .truncatingRemainder(dividingBy: 360.0)
            ZStack {
                Circle()
                    .stroke(Theme.brandOrange.opacity(0.22), lineWidth: 3)
                    .frame(width: 28, height: 28)
                Circle()
                    .trim(from: 0.0, to: 0.30)
                    .stroke(
                        Theme.brandAmber,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round)
                    )
                    .frame(width: 28, height: 28)
                    .rotationEffect(.degrees(angle))
            }
        }
        .frame(height: 30)
    }
}

private let brandIconImage: NSImage? = {
    if let url = Bundle.main.url(forResource: "BrandIcon", withExtension: "png") {
        return NSImage(contentsOf: url)
    }
    return nil
}()

struct ContentView: View {
    @ObservedObject var vpn: VPNManager

    var body: some View {
        ZStack {
            LinearGradient(colors: [Theme.bgTop, Theme.bgBottom], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            RadialGradient(
                colors: [ambientGlowColor.opacity(0.22), .clear],
                center: .init(x: 0.5, y: 0.30),
                startRadius: 8,
                endRadius: 195
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                switch vpn.activeTab {
                case .home: homeView
                case .settings: settingsView
                case .logs: logsView
                }
            }
            .padding(18)
        }
        .frame(width: 316)
        .preferredColorScheme(.dark)
        .onAppear {
            vpn.refreshHelperStatus()
            vpn.refreshPasswordStatus()
            vpn.refreshNetworkContext()
            vpn.refreshLaunchAtLogin()
            vpn.syncRunningTunnelStatus(autoHealStaleDNS: false)
            if !vpn.hasSavedPassword {
                vpn.editingCredentials = true
            }
        }
        .onDisappear {
            // Stop hidden TextField cursor blink timers & re-mask password preview when popover closes
            vpn.showPasswordText = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        .onChange(of: vpn.state) { _, _ in
            vpn.refreshNetworkContext()
        }
    }

    private var ambientGlowColor: Color {
        switch vpn.state {
        case .connected: return Theme.connected
        case .connecting, .disconnecting: return Theme.brandOrange
        case .failed: return Theme.danger
        case .disconnected: return Theme.brandOrange.opacity(0.55)
        }
    }

    private var statusAccent: Color {
        switch vpn.state {
        case .connected: return Theme.connected
        case .connecting, .disconnecting: return Theme.brandOrange
        case .failed: return Theme.danger
        case .disconnected: return Theme.textMuted
        }
    }

    // MARK: - Home

    private var homeView: some View {
        VStack(spacing: 16) {
            homeHeader

            if !vpn.helperReady {
                helperSetupCard
            } else if vpn.helperNeedsUpdate && !vpn.state.isConnected && !vpn.state.isBusy {
                helperUpdateBanner
            } else if !vpn.isConfigured && !vpn.state.isConnected && !vpn.state.isBusy {
                configHintCard
            }

            heroPowerSection

            if vpn.state.isConnected {
                connectedStatsCard
            } else {
                if vpn.onDirectLAN {
                    directLANPill
                }
                if vpn.isConfigured {
                    if !vpn.hasSavedPassword || vpn.editingCredentials {
                        inlineLoginCard
                    } else {
                        savedAccountPill
                    }
                }
            }

            if case .failed(let msg) = vpn.state {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.danger)
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.danger.opacity(0.95))
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.danger.opacity(0.28), lineWidth: 1))
            }

            if !vpn.notice.isEmpty {
                Text(vpn.notice)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            homeFooterBar
        }
    }

    private var homeHeader: some View {
        HStack(spacing: 9) {
            if let img = brandIconImage {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("OarLink")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("SSL VPN")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.textMuted)
            }

            Spacer()

            HStack(spacing: 2) {
                headerIconButton(systemName: "doc.text", help: "日志") {
                    vpn.notice = ""
                    vpn.activeTab = .logs
                }
                headerIconButton(systemName: "gearshape", help: "设置") {
                    vpn.notice = ""
                    vpn.activeTab = .settings
                }
                headerIconButton(systemName: "power", help: "退出") {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    private func headerIconButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(Theme.textSecondary.opacity(0.85))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var heroPowerSection: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .stroke(
                        vpn.state.isConnected ? Theme.connected.opacity(0.22) : Theme.brandOrange.opacity(0.12),
                        lineWidth: 14
                    )
                    .frame(width: 126, height: 126)

                Circle()
                    .stroke(
                        LinearGradient(colors: ringColors, startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 2.5
                    )
                    .frame(width: 120, height: 120)

                Button {
                    vpn.toggleConnection()
                } label: {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: buttonCoreColors, startPoint: .top, endPoint: .bottom))
                            .frame(width: 102, height: 102)
                            .shadow(
                                color: (vpn.state.isConnected ? Theme.connected : Theme.brandOrange).opacity(0.26),
                                radius: 14, x: 0, y: 4
                            )
                        VStack(spacing: 5) {
                            if vpn.state.isBusy {
                                AmberSpinner()
                            } else {
                                Image(systemName: "power")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(vpn.state.isConnected ? Color.white : Theme.brandOrange)
                            }
                            Text(heroButtonCaption)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(vpn.state.isConnected ? Color.white.opacity(0.95) : Theme.textSecondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(vpn.state == .disconnecting || !vpn.helperReady)
            }
            .padding(.top, 6)

            VStack(spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(statusAccent).frame(width: 6.5, height: 6.5)
                    Text(heroStatusTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                }
                if vpn.state.isConnected, let start = vpn.connectedAt {
                    TimelineView(.periodic(from: start, by: 1.0)) { context in
                        Text(Self.formatElapsed(from: start, to: context.date))
                            .font(.system(size: 18, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.connected)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var ringColors: [Color] {
        switch vpn.state {
        case .connected: return [Theme.connected, Theme.connected.opacity(0.35)]
        case .connecting, .disconnecting: return [Theme.brandAmber, Theme.brandOrange.opacity(0.25)]
        case .failed: return [Theme.danger, Theme.danger.opacity(0.3)]
        case .disconnected: return [Color.white.opacity(0.18), Theme.brandOrange.opacity(0.38)]
        }
    }

    private var buttonCoreColors: [Color] {
        switch vpn.state {
        case .connected:
            return [Color(red: 0.08, green: 0.62, blue: 0.43), Color(red: 0.04, green: 0.46, blue: 0.33)]
        case .connecting, .disconnecting:
            return [Color(red: 0.22, green: 0.16, blue: 0.13), Color(red: 0.13, green: 0.11, blue: 0.13)]
        case .failed:
            return [Color(red: 0.24, green: 0.11, blue: 0.13), Color(red: 0.13, green: 0.09, blue: 0.12)]
        case .disconnected:
            return [Color(red: 0.14, green: 0.18, blue: 0.27), Color(red: 0.09, green: 0.12, blue: 0.19)]
        }
    }

    private var heroButtonCaption: String {
        switch vpn.state {
        case .connected: return "断开"
        case .connecting: return "取消"
        case .disconnecting: return "断开中"
        case .disconnected, .failed: return "连接"
        }
    }

    private var heroStatusTitle: String {
        switch vpn.state {
        case .connected: return "已连接"
        case .connecting: return "连接中…"
        case .disconnecting: return "断开中…"
        case .failed, .disconnected: return "未连接"
        }
    }

    private var helperSetupCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill").foregroundStyle(Theme.brandOrange).font(.system(size: 12))
                Text("首次需授权免密组件（仅 1 次）")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textPrimary)
            }
            Button {
                vpn.installHelper()
            } label: {
                Text("立即授权")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 5)
            }
            .buttonStyle(.borderedProminent).tint(Theme.brandOrange)
        }
        .padding(12)
        .background(Theme.brandOrange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.brandOrange.opacity(0.28), lineWidth: 1))
    }

    private var helperUpdateBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .foregroundStyle(Theme.brandAmber)
                .font(.system(size: 13))
            Text("免密组件有新版本")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button("一键更新") {
                vpn.installHelper()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.brandAmber)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Theme.brandOrange.opacity(0.16), in: Capsule())
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Theme.brandOrange.opacity(0.26), lineWidth: 1))
    }

    private var configHintCard: some View {
        Button {
            vpn.notice = ""
            vpn.activeTab = .settings
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3").foregroundStyle(Theme.brandAmber)
                Text("配置网关地址与证书指纹")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
            }
            .padding(11)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Theme.cardBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var directLANPill: some View {
        HStack(spacing: 6) {
            Image(systemName: "network").font(.system(size: 11)).foregroundStyle(Theme.infoBlue)
            Text("已在直连网段 · 无需连接")
                .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.infoBlue)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Theme.infoBlue.opacity(0.12), in: Capsule())
    }

    private var inlineLoginCard: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "person.fill").font(.system(size: 12)).foregroundStyle(Theme.textMuted).frame(width: 16)
                TextField("账号", text: $vpn.username)
                    .textFieldStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Theme.textPrimary)
                    .onChange(of: vpn.username) { _, _ in vpn.refreshPasswordStatus() }
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(Theme.fieldBg, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.cardBorder, lineWidth: 1))

            HStack(spacing: 8) {
                Image(systemName: "lock.fill").font(.system(size: 12)).foregroundStyle(Theme.textMuted).frame(width: 16)
                Group {
                    if vpn.showPasswordText {
                        TextField("密码", text: $vpn.passwordDraft)
                    } else {
                        SecureField("密码", text: $vpn.passwordDraft)
                    }
                }
                .textFieldStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Theme.textPrimary)
                .onSubmit { if vpn.helperReady { vpn.connectWithDraftIfNeeded() } }

                Button { vpn.showPasswordText.toggle() } label: {
                    Image(systemName: vpn.showPasswordText ? "eye.slash" : "eye")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.textMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(Theme.fieldBg, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.cardBorder, lineWidth: 1))

            HStack(spacing: 8) {
                if vpn.hasSavedPassword {
                    Button("取消") {
                        vpn.editingCredentials = false
                        vpn.passwordDraft = ""
                        vpn.showPasswordText = false
                    }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                }
                Button {
                    vpn.connectWithDraftIfNeeded()
                } label: {
                    Text(vpn.passwordDraft.isEmpty ? "连接" : "保存并连接")
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                        .background(
                            LinearGradient(colors: [Theme.brandAmber, Theme.brandOrange], startPoint: .leading, endPoint: .trailing),
                            in: RoundedRectangle(cornerRadius: 9)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!vpn.helperReady || vpn.state.isBusy)
            }
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.cardBorder, lineWidth: 1))
    }

    private var savedAccountPill: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.fill").font(.system(size: 15)).foregroundStyle(Theme.brandOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text(vpn.username).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                Text("Keychain").font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textMuted)
            }
            Spacer()
            Button("更换") { vpn.editingCredentials = true }
                .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.brandAmber)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Theme.brandOrange.opacity(0.12), in: Capsule())
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.cardBorder, lineWidth: 1))
    }

    private var connectedStatsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("IP").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                    Text(vpn.assignedIP.isEmpty ? "—" : vpn.assignedIP)
                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Rectangle().fill(Theme.cardBorder).frame(width: 1, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text("接口").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                    Text(vpn.interfaceName.isEmpty ? "—" : vpn.interfaceName)
                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.connected)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !vpn.routes.isEmpty {
                Divider().background(Theme.cardBorder)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    ForEach(vpn.routes, id: \.self) { cidr in
                        Text(cidr)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

            if !vpn.activeDNSLabel.isEmpty {
                Divider().background(Theme.cardBorder)
                HStack(spacing: 6) {
                    Text("DNS").font(.system(size: 10)).foregroundStyle(Theme.textMuted)
                    Spacer()
                    Text(vpn.activeDNSLabel)
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.connected.opacity(0.22), lineWidth: 1))
    }

    private var homeFooterBar: some View {
        HStack(spacing: 8) {
            Circle().fill(vpn.autoDNS ? Theme.connected : Theme.textMuted).frame(width: 5, height: 5)
            Text(vpn.autoDNS ? "DNS 自动" : "DNS 默认")
                .font(.system(size: 10.5)).foregroundStyle(Theme.textMuted)
            Spacer()
            Text("arm64")
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textMuted.opacity(0.8))
        }
        .padding(.top, 2)
    }

    // MARK: - Settings View

    private var settingsView: some View {
        VStack(alignment: .leading, spacing: 11) {
            subpageHeader(title: "设置")

            VStack(alignment: .leading, spacing: 8) {
                labeledField(title: "网关", text: $vpn.gateway, placeholder: "https://vpn.example.com:443", mono: true)

                HStack(spacing: 6) {
                    Text("指纹").font(.system(size: 11)).foregroundStyle(Theme.textSecondary).frame(width: 42, alignment: .leading)
                    TextField("64 位 SHA-256", text: $vpn.serverCert)
                        .textFieldStyle(.plain).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(Theme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.cardBorder, lineWidth: 1))
                    Button {
                        vpn.fetchGatewayFingerprint()
                    } label: {
                        Text(vpn.fetchingCert ? "…" : "获取")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.brandAmber)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Theme.brandOrange.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .disabled(vpn.fetchingCert)
                }

                labeledField(title: "账号", text: $vpn.username, placeholder: "VPN 账号", mono: false)
                    .onChange(of: vpn.username) { _, _ in vpn.refreshPasswordStatus() }
                labeledField(title: "DNS", text: $vpn.dnsServers, placeholder: "可选，逗号分隔", mono: true)
                labeledField(title: "直连", text: $vpn.directLanPrefix, placeholder: "可选，如 10.0.", mono: true)
                    .onChange(of: vpn.directLanPrefix) { _, _ in vpn.refreshNetworkContext() }

                if !vpn.notice.isEmpty {
                    Text(vpn.notice).font(.system(size: 10.5)).foregroundStyle(Theme.brandAmber)
                }

                HStack {
                    Button("清除已存密码") { vpn.clearSavedPassword() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.danger)
                    Spacer()
                    if !vpn.helperReady || vpn.helperNeedsUpdate {
                        Button(vpn.helperReady ? "更新免密组件" : "安装免密组件") {
                            vpn.installHelper()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.brandAmber)
                    }
                }
            }
            .padding(12)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.cardBorder, lineWidth: 1))

            VStack(spacing: 9) {
                Toggle(isOn: $vpn.autoDNS) {
                    Text("自动切换 DNS（断开还原）").font(.system(size: 12)).foregroundStyle(Theme.textPrimary)
                }
                .toggleStyle(.switch).controlSize(.mini).tint(Theme.brandOrange)

                Divider().background(Theme.cardBorder)

                Toggle(isOn: Binding(get: { vpn.launchAtLogin }, set: { vpn.setLaunchAtLogin($0) })) {
                    Text("开机自动启动").font(.system(size: 12)).foregroundStyle(Theme.textPrimary)
                }
                .toggleStyle(.switch).controlSize(.mini).tint(Theme.brandOrange)
            }
            .padding(12)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.cardBorder, lineWidth: 1))
        }
    }

    private func labeledField(title: String, text: Binding<String>, placeholder: String, mono: Bool) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).frame(width: 42, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(mono ? .system(size: 11, design: .monospaced) : .system(size: 12))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Theme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.cardBorder, lineWidth: 1))
        }
    }

    // MARK: - Logs View

    private var logsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                subpageHeader(title: "日志")
                Spacer()
                Button("复制") { vpn.copyLogs() }
                    .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Theme.brandAmber)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.brandOrange.opacity(0.14), in: Capsule())
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if vpn.logs.isEmpty {
                        Text("暂无日志").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    } else {
                        ForEach(Array(vpn.logs.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 245).padding(10)
            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.cardBorder, lineWidth: 1))
        }
    }

    private static func formatElapsed(from start: Date, to now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince(start)))
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    private func subpageHeader(title: String) -> some View {
        HStack(spacing: 8) {
            Button {
                vpn.notice = ""
                vpn.activeTab = .home
            } label: {
                Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textPrimary)
                    .frame(width: 24, height: 24).background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.textPrimary)
        }
    }
}
