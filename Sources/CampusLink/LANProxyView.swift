import CampusNetwork
import SwiftUI

struct LANProxyView: View {
    @ObservedObject var model: AppModel
    @State private var portText = "18798"
    @State private var showsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                Label("局域网分流代理", systemImage: "wifi")
                    .font(.system(size: 14, weight: .semibold))
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                    .help("其他局域网设备配置此 HTTP 或 SOCKS5 代理后，新连接在通过检查的虚拟出口之间轮询直连。与本机系统聚合独立且互斥，不修改本机代理设置，也不接管本机流量。仅允许所选地址所在子网的客户端接入。")
                    .accessibilityLabel("局域网分流代理说明")
                Spacer()
                Text(model.lanProxy.phase.label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(statusColor.opacity(0.08), in: Capsule())
            }
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本机局域网地址").font(.system(size: 11)).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Picker("本机局域网地址", selection: selectedAddress) {
                                Text("请选择接入地址").tag("")
                                ForEach(model.lanAddresses) { address in
                                    Text(address.label).tag(addressKey(address.interfaceName, address.address))
                                }
                                if !selectedAddress.wrappedValue.isEmpty, !hasSelectedAddress {
                                    Text("\(model.settings.lanProxy.listenAddress) · \(model.settings.lanProxy.interfaceName)（不可用）")
                                        .tag(selectedAddress.wrappedValue)
                                }
                            }.labelsHidden()
                            Button { model.refreshLANAddresses() } label: {
                                if model.isRefreshingLANAddresses { ProgressView().controlSize(.small) }
                                else { Image(systemName: "arrow.clockwise") }
                            }.buttonStyle(.bordered)
                                .disabled(model.isRefreshingLANAddresses)
                                .help("刷新本机局域网地址").accessibilityLabel("刷新本机局域网地址")
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("HTTP / SOCKS5 端口").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("18798", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 132)
                            .accessibilityLabel("局域网代理端口")
                            .onChange(of: portText) { value in
                                if let port = Int(value) { model.settings.lanProxy.port = port }
                            }
                    }
                }
                Toggle("身份认证", isOn: $model.settings.lanProxy.authenticationEnabled)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12))
                if model.settings.lanProxy.authenticationEnabled {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("用户名").font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("用户名", text: $model.settings.lanProxy.username)
                                .textFieldStyle(.roundedBorder).font(.system(size: 12))
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("密码").font(.system(size: 11)).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                Group {
                                    if showsPassword {
                                        TextField("密码", text: $model.settings.lanProxy.password)
                                    } else {
                                        SecureField("密码", text: $model.settings.lanProxy.password)
                                    }
                                }.textFieldStyle(.roundedBorder).font(.system(size: 12))
                                Button { showsPassword.toggle() } label: {
                                    Image(systemName: showsPassword ? "eye.slash" : "eye")
                                }.buttonStyle(.borderless)
                                    .help(showsPassword ? "隐藏密码" : "显示密码")
                                    .accessibilityLabel(showsPassword ? "隐藏密码" : "显示密码")
                            }
                        }
                    }
                } else {
                    Text("认证已关闭，所选地址同一子网内的设备均可连接。")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                }
            }.disabled(model.isSessionActive || model.isLoadingLANCredentials)
            if model.isLoadingLANCredentials || model.isSavingLANCredentials {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(model.isLoadingLANCredentials ? "正在读取钥匙串凭据…" : "正在保存代理密码…")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if let message = model.lanCredentialMessage {
                HStack(alignment: .top, spacing: 8) {
                    Text(message).font(.system(size: 11)).foregroundStyle(.orange)
                    Spacer(minLength: 0)
                    Button("重试") { model.retryLANCredentials() }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(model.isSessionActive || model.isLoadingLANCredentials || model.isSavingLANCredentials)
                }
            }
            if let message = model.lanAddressMessage {
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if model.isSessionActive && !model.isLANProxySession {
                Text("请先停止当前连接，再启动局域网代理。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else if !model.isSessionActive {
                if !portIsValid {
                    Text("端口需为 1024 至 65535 之间的整数。")
                        .font(.system(size: 11)).foregroundStyle(.orange)
                } else if let issue = model.lanProxyConfigurationIssue {
                    Text(issue).font(.system(size: 11)).foregroundStyle(.orange)
                }
            }
            HStack(spacing: 10) {
                if model.isLANProxySession && model.isSessionActive {
                    Button("停止局域网代理") { model.stop() }
                        .buttonStyle(.bordered)
                        .disabled(model.stopInProgress || model.phase == .stopping)
                } else {
                    Button("启动局域网代理") { model.startLANProxy() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canStartLANProxy || !portIsValid)
                }
                Spacer()
                if model.lanProxy.phase == .running && model.lanProxy.isActive {
                    Label("\(model.lanProxy.exitCount) 个出口", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if let endpoint = model.lanProxyEndpoint {
                HStack(spacing: 8) {
                    Text(endpoint).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button { model.copyLANProxyEndpoint() } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless).help("复制代理地址，不包含账号密码")
                        .accessibilityLabel("复制局域网代理地址")
                }.padding(10).background(Palette.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
            Text(model.lanProxy.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
            Text("HTTP 与 SOCKS5 共用一个端口；在其他设备的代理设置中填写地址、端口及认证信息。密码保存在本机钥匙串。")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
        }
        .onAppear {
            portText = String(model.settings.lanProxy.port)
            model.refreshLANAddresses()
        }
        .onChange(of: model.settings.lanProxy.port) { value in
            if Int(portText) != value { portText = String(value) }
        }
    }

    private var selectedAddress: Binding<String> {
        Binding(get: {
            model.settings.lanProxy.listenAddress.isEmpty ? ""
                : addressKey(model.settings.lanProxy.interfaceName, model.settings.lanProxy.listenAddress)
        }, set: { value in
            guard !model.isSessionActive else { return }
            if let address = model.lanAddresses.first(where: { addressKey($0.interfaceName, $0.address) == value }) {
                model.selectLANAddress(address)
            } else if value.isEmpty {
                model.settings.lanProxy.interfaceName = ""
                model.settings.lanProxy.listenAddress = ""
            }
        })
    }

    private var hasSelectedAddress: Bool {
        model.lanAddresses.contains {
            $0.interfaceName == model.settings.lanProxy.interfaceName && $0.address == model.settings.lanProxy.listenAddress
        }
    }

    private var portIsValid: Bool {
        guard let port = Int(portText), String(port) == portText else { return false }
        return (1024...65535).contains(port)
    }

    private var statusColor: Color {
        model.lanProxy.phase == .failed ? .orange : model.lanProxy.phase == .running ? Palette.green : .secondary
    }

    private func addressKey(_ interfaceName: String, _ address: String) -> String { "\(interfaceName)|\(address)" }
}
