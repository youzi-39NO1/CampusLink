import CampusNetwork
import SwiftUI

enum Palette {
    static let green = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.46, green: 0.79, blue: 0.62, alpha: 1)
            : NSColor(red: 0.13, green: 0.43, blue: 0.32, alpha: 1)
    })
    static let ink = Color(red: 0.10, green: 0.18, blue: 0.16)
    static let line = Color.primary.opacity(0.08)
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showsAdvancedRouting = false
    @State private var showsOverviewNotice = false

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(model.selectedPage.rawValue).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Image(systemName: "lock.shield").font(.system(size: 12)).foregroundStyle(.secondary)
                        .help("设置保存在本机")
                        .accessibilityLabel("设置保存在本机")
                }.padding(.horizontal, 30).frame(height: 62)
                Divider()
                if model.selectedPage == .overview {
                    overview.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if let error = model.errorMessage { errorBanner(error) }
                            if !model.cleanupWarnings.isEmpty { errorBanner("部分清理未完成：" + model.cleanupWarnings.joined(separator: "；")) }
                            switch model.selectedPage {
                            case .overview: EmptyView()
                            case .network: NetworkSettingsView(model: model)
                            case .logs: logPage
                            }
                        }.padding(30).frame(maxWidth: 1100, alignment: .leading).frame(maxWidth: .infinity)
                    }
                }
                footer
            }.background(Color(nsColor: .windowBackgroundColor))
        }.tint(Palette.green)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted").font(.system(size: 25)).foregroundStyle(Palette.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text("CampusLink").font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("超级链路").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }.padding(.top, 44).padding(.bottom, 38).padding(.horizontal, 22)
            Text("工作空间").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary).padding(.leading, 24).padding(.bottom, 12)
            ForEach(AppPage.allCases) { page in
                Button { model.selectedPage = page } label: {
                    HStack(spacing: 12) {
                        Image(systemName: page.icon).frame(width: 19)
                        Text(page.rawValue)
                        Spacer()
                    }.font(.system(size: 13, weight: model.selectedPage == page ? .semibold : .regular))
                        .foregroundStyle(model.selectedPage == page ? Palette.green : Color.primary.opacity(0.72))
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background(model.selectedPage == page ? Palette.green.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 6)
            }
            Spacer()
            VStack(alignment: .leading, spacing: 11) {
                Label(model.phase.label, systemImage: "network").font(.system(size: 11))
                Label(model.connectionStatus, systemImage: model.isLANProxySession ? "wifi" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 10)).foregroundStyle(connectionStatusColor)
                Divider()
                Button { model.openLicenses() } label: {
                    HStack { Text("开源许可"); Spacer(); Image(systemName: "arrow.up.right").font(.system(size: 9)) }
                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                Text("\(CampusConstants.version)  /  开发预览").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
            }.padding(23)
        }.frame(width: 208).background(.regularMaterial)
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("网络概览").font(.system(size: 21, weight: .semibold))
                    Label(model.connectionStatus,
                          systemImage: model.isLANProxySession ? "wifi" : isTunRunning ? "checkmark.shield.fill" : "shield")
                        .font(.system(size: 11)).foregroundStyle(connectionStatusColor)
                        .help(model.connectionDetail)
                }
                Spacer(minLength: 8)
                if let date = model.startedAt {
                    TimelineView(.periodic(from: .now, by: model.settings.aggregationMode == .lowPower ? 2 : 1)) { context in
                        Text(duration(context.date.timeIntervalSince(date)))
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
                Button { showsAdvancedRouting.toggle() } label: { Image(systemName: "ellipsis.circle") }
                    .buttonStyle(.bordered).help("高级分流").accessibilityLabel("高级分流")
                    .popover(isPresented: $showsAdvancedRouting) { advancedRoutingPanel }
                connectionButton
            }
            aggregationSummary
            if let notice = overviewNotice {
                Button { showsOverviewNotice = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: notice.isError ? "exclamationmark.triangle" : "info.circle")
                        Text(notice.message).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.system(size: 9))
                    }.font(.system(size: 11))
                        .foregroundStyle(notice.isError ? Color.orange : .secondary)
                        .padding(.horizontal, 10).frame(height: 28)
                        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
                }.buttonStyle(.plain).help(notice.message)
                    .popover(isPresented: $showsOverviewNotice) {
                        ScrollView { Text(notice.message).font(.system(size: 12)).textSelection(.enabled).padding(20) }
                            .frame(width: 420, height: 220)
                    }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Label("链路聚合", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 13, weight: .semibold))
                    Image(systemName: "info.circle").foregroundStyle(.tertiary)
                        .help("所有出口同屏显示。连线表示逻辑关系；光点依据实际接口收发活动播放，接口速度包含网络控制报文，不等于业务吞吐。当前仅由工作进程确认入池总数。悬停查看 IP 和速度，点击查看详情。")
                        .accessibilityLabel("链路聚合说明")
                    Spacer()
                    Text("全部 \(model.displayExits.count) 路").font(.system(size: 10)).foregroundStyle(.secondary)
                    Button { model.selectedPage = .network } label: { Image(systemName: "slider.horizontal.3") }
                        .buttonStyle(.borderless).help("网络设置").accessibilityLabel("网络设置")
                }
                PortTopologyView(physicalInterface: model.settings.physicalInterface,
                                 exits: model.displayExits, isRunning: model.phase == .running, tun: model.tun,
                                 lanProxy: model.isLANProxySession ? model.lanProxy : nil,
                                 rateForPort: { model.portRate(for: $0) }, aggregationMode: model.settings.aggregationMode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity).card()
                .layoutPriority(1)
        }
    }

    private var overviewNotice: (message: String, isError: Bool)? {
        if let error = model.errorMessage { return (error, true) }
        if !model.cleanupWarnings.isEmpty { return ("部分清理未完成：" + model.cleanupWarnings.joined(separator: "；"), true) }
        if model.lanProxy.phase == .failed && model.lanProxy.isActive { return (model.lanProxy.detail, true) }
        if [.authorizing, .checking, .starting, .stopping, .failed].contains(model.phase) {
            return (model.message, model.phase == .failed)
        }
        return nil
    }

    private var advancedRoutingPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("高级分流").font(.system(size: 17, weight: .semibold))
                HStack {
                    Label("仅创建出口", systemImage: "square.stack.3d.up")
                    Spacer()
                    Button("创建") { model.createExitsOnly() }.buttonStyle(.bordered).disabled(!model.canStart)
                }
                Text("只创建配置中的虚拟网口与地址。主页主按钮启动本机 IPv4 系统聚合。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Divider()
                LANProxyView(model: model)
            }.padding(22)
        }.frame(width: 580, height: 560)
    }

    private var aggregationSummary: some View {
        HStack(alignment: .center, spacing: 12) {
            compactMetric("当前档位", icon: "slider.horizontal.3", value: model.settings.aggregationMode.title)
                .help("\(model.settings.exits.count) / \(model.settings.aggregationMode.maxExitCount) 个出口")
            compactMetric("物理协商", icon: "cable.connector", value: physicalLinkSpeed)
                .help("\(model.settings.physicalInterface) · 协商速率不代表实际下载速度")
            compactMetric("已入池", icon: "point.3.connected.trianglepath.dotted",
                          value: model.lanProxy.phase == .running && model.lanProxy.isActive
                            ? "\(model.lanProxy.exitCount) 个" : isTunRunning ? "\(model.tun.exitCount) 个" : "待确认")
                .help("工作进程报告的实际入池出口总数")
            compactTraffic("合计接收", icon: "arrow.down", value: model.aggregatePortRates?.received)
            compactTraffic("合计发送", icon: "arrow.up", value: model.aggregatePortRates?.sent)
        }.padding(.horizontal, 14).padding(.vertical, 12).card()
            .help("接口流量包含控制报文；有效采样 \(model.aggregatePortRates?.sampledCount ?? 0) / \(model.readyExits.count) 个就绪出口。样本不全时仅表示已采样出口合计，MB/s 按十进制计算。")
    }

    private func compactMetric(_ title: String, icon: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12, weight: .semibold)).monospacedDigit().lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func compactTraffic(_ title: String, icon: String, value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value.map { String(format: "%.1f Mbps", $0 * 8 / 1_000_000) } ?? "—")
                .font(.system(size: 12, weight: .semibold)).monospacedDigit().lineLimit(1)
            Text(value.map { String(format: "%.2f MB/s", $0 / 1_000_000) } ?? "等待采样")
                .font(.system(size: 9)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var physicalLinkSpeed: String {
        guard let link = model.physicalLink else { return "未知" }
        guard link.isActive else { return "未连接" }
        guard let bits = link.speedBitsPerSecond, bits > 0 else { return "速率未知" }
        return bits >= 1_000_000_000
            ? String(format: "%.1f Gbps", Double(bits) / 1_000_000_000)
            : String(format: "%.0f Mbps", Double(bits) / 1_000_000)
    }

    private var isTunRunning: Bool { model.tun.phase == .running && model.tun.isActive }

    private var connectionStatusColor: Color {
        if model.isLANProxySession {
            return model.lanProxy.phase == .failed ? .orange : model.lanProxy.phase == .running ? Palette.green : .secondary
        }
        return model.tun.phase == .failed ? .orange : (isTunRunning ? Palette.green : .secondary)
    }

    private var logPage: some View {
        VStack(alignment: .leading, spacing: 21) {
            HStack {
                pageTitle("运行记录", subtitle: "查看网口创建、冲突探测、系统分流与清理结果。")
                Spacer()
                Button { model.exportDiagnostics() } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.bordered).help("导出脱敏诊断").accessibilityLabel("导出脱敏诊断")
            }
            Text("出口：\(model.phase.label)  ·  系统聚合：\(model.tun.phase.label)  ·  局域网代理：\(model.lanProxy.phase.label)")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            LogTextView(text: model.logs.isEmpty ? "尚无运行记录。创建虚拟出口后，实际检查与清理记录将显示在这里。" : model.logs)
                .frame(height: 390).clipShape(RoundedRectangle(cornerRadius: 12))
            Text("导出会隐藏常见 IP、MAC、UUID、URL 和敏感字段行；分享前请检查其余个人信息。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var connectionButton: some View {
        Button { if model.isSessionActive { model.stop() } else { model.start() } } label: {
            HStack(spacing: 7) {
                if model.isDiscoveringAddresses || [.authorizing, .checking, .starting, .stopping].contains(model.phase) || [.starting, .stopping].contains(model.tun.phase) || [.starting, .stopping].contains(model.lanProxy.phase) { ProgressView().controlSize(.small) }
                else { Image(systemName: model.isSessionActive ? "stop.fill" : "arrow.triangle.2.circlepath") }
                Text(model.isDiscoveringAddresses ? "正在配置 IP" : model.isSessionActive ? model.stopActionTitle : "启动聚合")
            }.font(.system(size: 12, weight: .semibold)).padding(.vertical, 6)
        }.buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(model.isDiscoveringAddresses || model.stopInProgress || model.phase == .stopping || (!model.isSessionActive && !model.canStart))
    }

    private var footer: some View {
        HStack {
            Label(nativeArchitecture, systemImage: "cpu")
            Spacer()
            Image(systemName: "info.circle").help("开发预览 · 内置直连核心 · IPv4 接管结果需实测")
                .accessibilityLabel("开发预览，内置直连核心，IPv4 接管结果需实测")
        }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 30).frame(height: 34).background(Color.primary.opacity(0.025))
    }
    private var nativeArchitecture: String {
        #if arch(arm64)
        return "Apple Silicon · arm64"
        #elseif arch(x86_64)
        return "Intel · x86_64"
        #else
        return "当前系统架构"
        #endif
    }
    private func pageTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 25, weight: .semibold))
            Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(4)
        }
    }
    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(message).font(.system(size: 12)).lineSpacing(3).textSelection(.enabled)
            Spacer()
        }.padding(15).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
    private func duration(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", value / 3600, (value / 60) % 60, value % 60)
    }
}

extension View {
    func card() -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.line, lineWidth: 1))
    }
}
