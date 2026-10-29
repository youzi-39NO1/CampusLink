import CampusNetwork
import SwiftUI

struct NetworkSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 23) {
            Text("网络设置").font(.system(size: 25, weight: .semibold))
            physicalConnection
            aggregationMode
            addressSettings
            Text(model.isSessionActive
                 ? "请先关闭系统分流并停止出口，再修改网络设置。"
                 : "设置自动保存在本机，启动出口时生效。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var aggregationMode: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("聚合档位", systemImage: "slider.horizontal.3")
                .font(.system(size: 14, weight: .semibold))
            Picker("聚合档位", selection: Binding(
                get: { model.settings.aggregationMode },
                set: { model.setAggregationMode($0) }
            )) {
                ForEach(AggregationMode.allCases) { mode in
                    Label(mode.title, systemImage: modeIcon(mode)).tag(mode)
                }
            }.pickerStyle(.segmented).labelsHidden()
                .accessibilityLabel("聚合档位，停止后可切换")
            Text(modeDescription).font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
            Text("切档自动调整为 10 / 32 / 128 个出口；缩减配置保存为备用。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Text("当前 \(model.settings.exits.count) / \(model.settings.aggregationMode.maxExitCount) 个出口 · 备用 \(model.settings.reservedExits.count) 个")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .help("扩展时优先恢复备用出口的 IP 和启用状态，再补充 IP 为空的新出口。切换仅保存配置，启动时生效。")
        }.padding(23).card().disabled(model.isSessionActive)
    }

    private var modeDescription: String {
        switch model.settings.aggregationMode {
        case .lowPower: "最多 10 个出口，降低统计和界面刷新频率，关闭流动动画。"
        case .standard: "最多 32 个出口，保留实时状态与链路动画。"
        case .aggressive: "最多 128 个出口，使用 mixed 转发方式；实际速度仍取决于物理链路、上游网络与设备性能，性能效果需实测。"
        }
    }

    private func modeIcon(_ mode: AggregationMode) -> String {
        switch mode {
        case .lowPower: "leaf"
        case .standard: "slider.horizontal.3"
        case .aggressive: "bolt.fill"
        }
    }

    private var physicalConnection: some View {
        VStack(alignment: .leading, spacing: 19) {
            Label("物理连接", systemImage: "cable.connector").font(.system(size: 14, weight: .semibold))
            HStack {
                Picker("有线网卡", selection: $model.settings.physicalInterface) {
                    Text("请选择网卡").tag("")
                    ForEach(model.interfaces) { Text($0.label).tag($0.device) }
                    if !model.settings.physicalInterface.isEmpty && !model.interfaces.contains(where: { $0.device == model.settings.physicalInterface }) {
                        Text(model.settings.physicalInterface + "（当前未检测到）").tag(model.settings.physicalInterface)
                    }
                }
                Button { model.refreshInterfaces() } label: { Image(systemName: "arrow.clockwise") }
                    .help("重新检测网卡").accessibilityLabel("重新检测网卡")
            }
            if model.interfaces.isEmpty {
                Text("没有检测到有线网卡，请连接网卡后重新检测。")
                    .font(.system(size: 11)).foregroundStyle(.orange)
            }
        }.padding(23).card().disabled(model.isSessionActive)
    }

    private var addressSettings: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack(spacing: 12) {
                Label("IP 地址", systemImage: "network").font(.system(size: 14, weight: .semibold))
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                    .help("填写上游网关和掩码后，点击自动配置 IP，为所有已启用且地址为空的出口探测并填写可用地址。已有地址保留，并避开备用出口中已保存的 IP；探测支持 /22 至 /30 的子网，创建出口时会再次检查冲突。ARP 未收到回应只表示当时未发现冲突，不保证上游允许联网。")
                    .accessibilityLabel("自动配置 IP 说明")
                Spacer()
                if model.isDiscoveringAddresses {
                    ProgressView().controlSize(.small)
                    Button { model.cancelAddressDiscovery() } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless).help("取消自动配置 IP").accessibilityLabel("取消自动配置 IP")
                } else {
                    Button { model.discoverAddresses() } label: { Label("自动配置 IP", systemImage: "wand.and.stars") }
                        .buttonStyle(.bordered).disabled(!model.canDiscoverAddresses)
                        .help("探测全部已启用且尚未填写 IPv4 的出口，保留已有地址并避开备用 IP；不受当前多选范围影响")
                }
                Button { model.addExit() } label: { Image(systemName: "plus") }
                    .buttonStyle(.bordered).help("优先恢复一个备用出口及其 IP，没有备用时添加空白出口；\(model.settings.aggregationMode.title)最多 \(model.settings.aggregationMode.maxExitCount) 个")
                    .accessibilityLabel("添加出口")
                    .disabled(model.isSessionActive || model.settings.exits.count >= model.settings.aggregationMode.maxExitCount)
            }
            if let message = model.discoveryMessage, !message.isEmpty {
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 22) {
                settingField("子网掩码", placeholder: "255.255.255.0", text: $model.settings.netmask)
                settingField("上游网关", placeholder: "例如 192.168.1.1", text: $model.settings.gateway)
            }.disabled(model.isSessionActive)
            Divider()
            selectionToolbar
            exitRows
        }.padding(23).card()
    }

    private var selectionToolbar: some View {
        HStack(spacing: 10) {
            Button { model.toggleAllExitSelection() } label: {
                Image(systemName: model.areAllExitsSelected ? "checkmark.square.fill" : "checkmark.square")
            }
            .help(model.areAllExitsSelected ? "取消全选" : "全选出口")
            .accessibilityLabel(model.areAllExitsSelected ? "取消全选" : "全选出口")
            Button { model.invertExitSelection() } label: { Image(systemName: "arrow.triangle.swap") }
                .help("反选出口").accessibilityLabel("反选出口")
            Button { model.clearExitSelection() } label: { Image(systemName: "xmark.square") }
                .help("取消选择").accessibilityLabel("取消选择")
                .disabled(model.selectedExitIndices.isEmpty)
            Text("已选 \(model.selectedExitIndices.count) / \(model.settings.exits.count)")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            Spacer(minLength: 8)
            batchButton("批量启用", icon: "power.circle", action: .enable)
            batchButton("批量停用", icon: "pause.circle", action: .disable)
            batchButton("清空所选 IP", icon: "eraser", action: .clearAddress)
            Button { model.applyToSelectedExits(.delete) } label: { Image(systemName: "trash") }
                .help(model.selectedExitIndices.count == model.settings.exits.count
                      ? "至少保留一个出口，无法删除全部出口" : "删除所选出口")
                .accessibilityLabel("删除所选出口，至少保留一个")
                .disabled(!model.canDeleteSelectedExits)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(model.isSessionActive)
    }

    private var exitRows: some View {
        LazyVStack(spacing: 12) {
            HStack(spacing: 12) {
                Text("选择").frame(width: 30)
                Text("出口").frame(width: 56, alignment: .leading)
                Text("接口").frame(width: 66, alignment: .leading)
                Text("IPv4 地址").frame(maxWidth: .infinity, alignment: .leading)
                Text("启用").frame(width: 58, alignment: .leading)
                Color.clear.frame(width: 18, height: 1)
            }.font(.system(size: 10)).foregroundStyle(.secondary)
            ForEach($model.settings.exits) { $exit in
                HStack(spacing: 12) {
                    Toggle("选择出口 \(exit.index + 1)", isOn: Binding(
                        get: { model.selectedExitIndices.contains(exit.index) },
                        set: { model.setExitSelected(exit.index, isSelected: $0) }
                    ))
                    .toggleStyle(.checkbox).labelsHidden().frame(width: 30)
                    .help("选择出口 \(exit.index + 1)，用于批量操作")
                    .accessibilityLabel("选择出口 \(exit.index + 1)")
                    Text("出口 \(exit.index + 1)").font(.system(size: 12)).frame(width: 56, alignment: .leading)
                    Text(exit.interfaceName).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary).frame(width: 66, alignment: .leading)
                    TextField("IPv4 地址（可留空）", text: $exit.address)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                        .disabled(!exit.isEnabled)
                        .accessibilityLabel("出口 \(exit.index + 1) 的 IPv4 地址")
                    Toggle("启用", isOn: $exit.isEnabled)
                        .toggleStyle(.checkbox).font(.system(size: 11)).frame(width: 58, alignment: .leading)
                        .accessibilityLabel("启用出口 \(exit.index + 1)")
                    Button { model.removeExit(at: exit.index) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).frame(width: 18)
                        .help("删除出口 \(exit.index + 1)")
                        .accessibilityLabel("删除出口 \(exit.index + 1)")
                        .disabled(model.settings.exits.count <= 1)
                }
            }
        }.disabled(model.isSessionActive)
    }

    private func batchButton(_ title: String, icon: String, action: ExitBatchAction) -> some View {
        Button { model.applyToSelectedExits(action) } label: { Image(systemName: icon) }
            .help(title).accessibilityLabel(title)
            .disabled(model.selectedExitIndices.isEmpty)
    }

    private func settingField(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
        }.frame(maxWidth: .infinity)
    }
}
