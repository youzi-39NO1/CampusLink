import CampusNetwork
import SwiftUI

/// A logical link diagram. Interface counters drive the particles; they are
/// not a measurement of application throughput or a per-exit health result.
struct PortTopologyView: View {
    let physicalInterface: String
    let exits: [ExitSnapshot]
    let isRunning: Bool
    let tun: TunSnapshot
    let lanProxy: LANProxySnapshot?
    let rateForPort: (Int) -> PortTrafficRate?
    let aggregationMode: AggregationMode

    @State private var selectedPort: Int?
    @State private var hoveredPort: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var forwardingRunning: Bool {
        if let lanProxy { return isRunning && lanProxy.phase == .running && lanProxy.isActive }
        return isRunning && tun.phase == .running && tun.isActive
    }
    private var pooledExitCount: Int { lanProxy?.exitCount ?? tun.exitCount }
    private var configuredCount: Int { exits.filter { $0.status == .ready && $0.isUp != false }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("\(configuredCount) / \(exits.count) 个出口已配置", systemImage: "point.3.connected.trianglepath.dotted")
                if forwardingRunning {
                    Text("\(pooledExitCount) 个出口入池").foregroundStyle(Palette.green)
                }
                Spacer(minLength: 0)
                Text("悬停看速度 · 点击看详情").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)

            GeometryReader { geometry in
                let layout = LinkDiagramLayout(width: geometry.size.width, height: geometry.size.height, count: exits.count)
                ZStack(alignment: .topLeading) {
                    // One clock for all connections; node text and controls
                    // stay outside the animation subtree.
                    LinkWires(exits: exits, layout: layout, isRunning: isRunning,
                              forwardingRunning: forwardingRunning,
                              rateForPort: rateForPort,
                              allowsAnimation: aggregationMode.allowsFlowAnimation && !reduceMotion && scenePhase == .active)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    physicalNode.frame(width: 224, height: 34).position(layout.physical)
                    ForEach(Array(exits.enumerated()), id: \.element.id) { index, snapshot in
                        portNode(snapshot, layout: layout)
                            .frame(width: layout.portWidth, height: layout.portHeight)
                            .position(layout.port(index))
                    }
                    aggregationNode.frame(width: 178, height: 36).position(layout.hub)
                    computerNode.frame(width: 138, height: 36).position(layout.computer)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            portLegend.frame(height: 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: exits.map(\.index)) { _ in
            selectedPort = nil
            hoveredPort = nil
        }
    }

    private var physicalNode: some View {
        HStack(spacing: 9) {
            Image(systemName: "cable.connector.horizontal")
                .font(.system(size: 20, weight: .medium)).foregroundStyle(Palette.green)
            Text(physicalInterface.isEmpty ? "未选择网卡" : physicalInterface)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
            Text(isRunning ? "物理入口" : "等待启动")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Palette.green.opacity(0.18), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .help(physicalInterface.isEmpty ? "请在网络设置中选择有线网卡" : "同一物理网卡上的多个虚拟出口")
    }

    private var aggregationNode: some View {
        HStack(spacing: 8) {
            Image(systemName: forwardingRunning ? "arrow.triangle.merge" : "point.3.connected.trianglepath.dotted")
                .font(.system(size: 19, weight: .medium)).foregroundStyle(hubColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(lanProxy == nil ? "超级链路" : "局域网代理").font(.system(size: 11, weight: .semibold))
                Text(forwardingRunning ? "\(pooledExitCount) 路参与分流" : hubStatus)
                    .font(.system(size: 9)).foregroundStyle(hubColor)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(hubColor.opacity(0.4), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .help(lanProxy?.detail ?? tun.detail)
    }

    private var computerNode: some View {
        HStack(spacing: 8) {
            Image(systemName: lanProxy == nil ? "laptopcomputer" : "laptopcomputer.and.iphone")
                .font(.system(size: 20))
                .foregroundStyle(forwardingRunning ? Palette.green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(lanProxy == nil ? "本机应用" : "局域网设备").font(.system(size: 11, weight: .semibold))
                Text(lanProxy == nil ? (forwardingRunning ? "IPv4 已接管" : "系统原路径")
                     : (forwardingRunning ? "HTTP / SOCKS5" : "等待代理启动"))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11))
        .accessibilityElement(children: .combine)
    }

    private var hubColor: Color {
        if let lanProxy { return lanProxy.phase == .failed ? .orange : forwardingRunning ? Palette.green : .secondary }
        if tun.phase == .failed { return .orange }
        return forwardingRunning ? Palette.green : .secondary
    }

    private var hubStatus: String {
        if let lanProxy {
            switch lanProxy.phase {
            case .idle, .stopped: return "代理未启动"
            case .starting: return "正在检查出口"
            case .stopping: return "正在关闭代理"
            case .failed: return "代理需要处理"
            case .running: return "状态待确认"
            }
        }
        switch tun.phase {
        case .idle, .stopped: return "聚合未启动"
        case .starting: return "正在检查出口"
        case .stopping: return "正在停止聚合"
        case .failed: return "聚合需要处理"
        case .running: return "状态待确认"
        }
    }

    private func portNode(_ snapshot: ExitSnapshot, layout: LinkDiagramLayout) -> some View {
        let color = linkColor(snapshot, isRunning: isRunning)
        let rate = currentPortRate(snapshot, isRunning: isRunning, rateForPort: rateForPort)
        let hasTraffic = (rate?.receivedBytesPerSecond ?? 0) > 0 || (rate?.sentBytesPerSecond ?? 0) > 0
        let showsAddress = layout.portWidth >= 68 && layout.portHeight >= 31
        let showsRates = layout.portWidth >= 100 && layout.portHeight >= 48
        return Button { selectedPort = snapshot.index } label: {
            VStack(alignment: showsAddress ? .leading : .center, spacing: showsRates ? 4 : 2) {
                HStack(spacing: layout.isCompact ? 3 : 5) {
                    Image(systemName: statusSymbol(snapshot.status))
                        .font(.system(size: layout.isCompact ? 8 : 9)).foregroundStyle(color)
                    Text(String(format: "%02d", snapshot.index + 1))
                        .font(.system(size: layout.isCompact ? 9 : 10, weight: .semibold, design: .monospaced))
                    if showsRates {
                        Text(snapshot.address ?? "未配置 IPv4")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(snapshot.address == nil ? .secondary : .primary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    } else if showsAddress {
                        Spacer(minLength: 0)
                    }
                }
                if showsAddress && !showsRates {
                    Text(snapshot.address ?? "未配置 IPv4")
                        .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                if showsRates {
                    HStack(spacing: 6) {
                        Label(formatRate(rate?.receivedBytesPerSecond), systemImage: "arrow.down")
                        Label(formatRate(rate?.sentBytesPerSecond), systemImage: "arrow.up")
                    }
                    .font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, layout.isCompact ? 3 : 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: showsAddress ? .leading : .center)
            .background {
                RoundedRectangle(cornerRadius: layout.isCompact ? 5 : 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: layout.isCompact ? 5 : 8).fill(color.opacity(hasTraffic ? 0.07 : 0)))
            }
            .overlay(RoundedRectangle(cornerRadius: layout.isCompact ? 5 : 8)
                .stroke(color.opacity(hoveredPort == snapshot.index ? 0.85 : (hasTraffic ? 0.65 : 0.28)),
                        lineWidth: hoveredPort == snapshot.index ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hoveredPort = snapshot.index }
            else if hoveredPort == snapshot.index { hoveredPort = nil }
        }
        .help("出口 \(snapshot.index + 1) · \(snapshot.interfaceName) · \(snapshot.status.label)\nIPv4：\(snapshot.address ?? "未配置")\n↓ \(formatRate(rate?.receivedBytesPerSecond))  ↑ \(formatRate(rate?.sentBytesPerSecond))\n点击查看详细信息")
        .accessibilityLabel("出口 \(snapshot.index + 1)，\(snapshot.status.label)，\(snapshot.address ?? "未配置 IPv4")")
        .popover(isPresented: Binding(
            get: { selectedPort == snapshot.index },
            set: { if !$0, selectedPort == snapshot.index { selectedPort = nil } }
        )) {
            PortDetailView(snapshot: snapshot, rate: rate)
                .frame(width: 280).padding(16)
        }
    }

    private var portLegend: some View {
        HStack(spacing: 13) {
            if let hovered = exits.first(where: { $0.index == hoveredPort }) {
                let rate = currentPortRate(hovered, isRunning: isRunning, rateForPort: rateForPort)
                Text("出口 \(hovered.index + 1)").fontWeight(.semibold)
                Text(hovered.address ?? "未配置 IPv4")
                Text("↓ \(formatRate(rate?.receivedBytesPerSecond))")
                Text("↑ \(formatRate(rate?.sentBytesPerSecond))")
                Spacer(minLength: 0)
                Text(hovered.status.label).foregroundStyle(linkColor(hovered, isRunning: isRunning))
            } else {
                legend("已配置", color: Palette.green)
                legend("异常", color: .orange)
                legend("待启用", color: .secondary)
                Spacer(minLength: 0)
                Text("所有出口同屏 · 连线表示逻辑关系").foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private func legend(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) { Circle().fill(color).frame(width: 5, height: 5); Text(title) }
    }
}

/// Fit every exit into the available viewport. Dense modes use numbered ports;
/// small groups have enough room to show their address and traffic directly.
private struct LinkDiagramLayout {
    let width: CGFloat
    let height: CGFloat
    let count: Int

    var columns: Int {
        if count <= 10 { return max(1, min(count, 5)) }
        if count <= 32 { return min(count, 8) }
        return min(count, 16)
    }
    var rows: Int { max(1, (count + columns - 1) / columns) }
    var isCompact: Bool { count > 32 }
    private var gridWidth: CGFloat { min(max(1, width - 8), CGFloat(columns) * 188) }
    private var gridLeft: CGFloat { (width - gridWidth) / 2 }
    private var columnPitch: CGFloat { gridWidth / CGFloat(columns) }
    private var gridTop: CGFloat { 58 }
    private var gridBottom: CGFloat { max(gridTop + 1, height - 63) }
    private var rowPitch: CGFloat { (gridBottom - gridTop) / CGFloat(rows) }
    var portWidth: CGFloat { max(1, columnPitch - (isCompact ? 10 : 12)) }
    var portHeight: CGFloat { max(1, min(count <= 10 ? 58 : 48, rowPitch - 4)) }
    var physical: CGPoint { CGPoint(x: width / 2, y: 18) }
    var hub: CGPoint { CGPoint(x: width / 2 - 95, y: height - 19) }
    var computer: CGPoint { CGPoint(x: width / 2 + 112, y: height - 19) }
    private var topBusY: CGFloat { 45 }
    private var bottomBusY: CGFloat { height - 49 }

    func port(_ index: Int) -> CGPoint {
        CGPoint(x: gridLeft + (CGFloat(index % columns) + 0.5) * columnPitch,
                y: gridTop + (CGFloat(index / columns) + 0.5) * rowPitch)
    }
    private func leftRailX(_ column: Int) -> CGFloat {
        gridLeft + (CGFloat(column) + 0.5) * columnPitch - portWidth / 2 - 4
    }
    private func rightRailX(_ column: Int) -> CGFloat {
        gridLeft + (CGFloat(column) + 0.5) * columnPitch + portWidth / 2 + 4
    }
    private func lastRow(in column: Int) -> Int { max(0, (count - 1 - column) / columns) }
    var physicalTrunk: LinkRoute {
        LinkRoute(points: [CGPoint(x: physical.x, y: physical.y + 17), CGPoint(x: physical.x, y: topBusY)])
    }
    var upperBus: LinkRoute {
        LinkRoute(points: [CGPoint(x: min(physical.x, leftRailX(0)), y: topBusY),
                           CGPoint(x: max(physical.x, leftRailX(columns - 1)), y: topBusY)])
    }
    var lowerBus: LinkRoute {
        LinkRoute(points: [CGPoint(x: min(hub.x, rightRailX(0)), y: bottomBusY),
                           CGPoint(x: max(hub.x, rightRailX(columns - 1)), y: bottomBusY)])
    }
    var hubTrunk: LinkRoute {
        LinkRoute(points: [CGPoint(x: hub.x, y: bottomBusY), CGPoint(x: hub.x, y: hub.y - 18)])
    }
    func incomingRail(_ column: Int) -> LinkRoute {
        LinkRoute(points: [CGPoint(x: leftRailX(column), y: topBusY),
                           CGPoint(x: leftRailX(column), y: port(lastRow(in: column) * columns + column).y)])
    }
    func outgoingRail(_ column: Int) -> LinkRoute {
        LinkRoute(points: [CGPoint(x: rightRailX(column), y: port(column).y),
                           CGPoint(x: rightRailX(column), y: bottomBusY)])
    }
    func inbound(_ index: Int) -> LinkRoute {
        let center = port(index)
        return LinkRoute(points: [CGPoint(x: leftRailX(index % columns), y: center.y),
                                  CGPoint(x: center.x - portWidth / 2, y: center.y)])
    }
    func outbound(_ index: Int) -> LinkRoute {
        let center = port(index)
        return LinkRoute(points: [CGPoint(x: center.x + portWidth / 2, y: center.y),
                                  CGPoint(x: rightRailX(index % columns), y: center.y)])
    }
    func incomingFlow(_ index: Int) -> LinkRoute {
        let center = port(index)
        let rail = leftRailX(index % columns)
        return LinkRoute(points: [CGPoint(x: rail, y: topBusY), CGPoint(x: rail, y: center.y),
                                  CGPoint(x: center.x - portWidth / 2, y: center.y)])
    }
    func outgoingFlow(_ index: Int) -> LinkRoute {
        let center = port(index)
        let rail = rightRailX(index % columns)
        return LinkRoute(points: [CGPoint(x: center.x + portWidth / 2, y: center.y),
                                  CGPoint(x: rail, y: center.y), CGPoint(x: rail, y: bottomBusY)])
    }
    func upperFlow(_ column: Int) -> LinkRoute {
        LinkRoute(points: [CGPoint(x: physical.x, y: physical.y + 17), CGPoint(x: physical.x, y: topBusY),
                           CGPoint(x: leftRailX(column), y: topBusY)])
    }
    func lowerFlow(_ column: Int) -> LinkRoute {
        LinkRoute(points: [CGPoint(x: rightRailX(column), y: bottomBusY), CGPoint(x: hub.x, y: bottomBusY),
                           CGPoint(x: hub.x, y: hub.y - 18)])
    }
    var system: LinkRoute {
        LinkRoute(points: [CGPoint(x: hub.x + 89, y: hub.y), CGPoint(x: computer.x - 69, y: computer.y)])
    }
}

private struct LinkRoute {
    let points: [CGPoint]
    var path: Path {
        Path { path in
            guard let first = points.first else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
        }
    }
    func point(_ progress: CGFloat) -> CGPoint {
        let segments = zip(points, points.dropFirst()).map { start, end in
            (start: start, end: end, length: hypot(end.x - start.x, end.y - start.y))
        }
        var remaining = segments.reduce(CGFloat.zero) { $0 + $1.length } * progress
        for segment in segments {
            if remaining <= segment.length, segment.length > 0 {
                let fraction = remaining / segment.length
                return CGPoint(x: segment.start.x + (segment.end.x - segment.start.x) * fraction,
                               y: segment.start.y + (segment.end.y - segment.start.y) * fraction)
            }
            remaining -= segment.length
        }
        return points.last ?? .zero
    }
}

private struct LinkWires: View {
    let exits: [ExitSnapshot]
    let layout: LinkDiagramLayout
    let isRunning: Bool
    let forwardingRunning: Bool
    let rateForPort: (Int) -> PortTrafficRate?
    let allowsAnimation: Bool

    private var hasTraffic: Bool {
        exits.contains { snapshot in
            guard let rate = currentRate(snapshot) else { return false }
            return rate.receivedBytesPerSecond > 0 || rate.sentBytesPerSecond > 0
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !allowsAnimation || !hasTraffic)) { timeline in
            Canvas { drawingContext, _ in
                var context = drawingContext
                let time = timeline.date.timeIntervalSinceReferenceDate
                var receives = false
                var sends = false
                var columnReceives = Set<Int>()
                var columnSends = Set<Int>()
                let configured = exits.contains { isConfigured($0) }
                stroke(layout.physicalTrunk, color: configured ? Palette.green : .secondary, active: configured, context: &context)
                stroke(layout.upperBus, color: configured ? Palette.green : .secondary, active: configured, context: &context)
                stroke(layout.lowerBus, color: forwardingRunning ? Palette.green : .secondary, active: forwardingRunning, context: &context)
                stroke(layout.hubTrunk, color: forwardingRunning ? Palette.green : .secondary, active: forwardingRunning, context: &context)
                for column in 0..<layout.columns {
                    let group = exits.enumerated().filter { $0.offset % layout.columns == column }.map(\.element)
                    let active = group.contains { isConfigured($0) }
                    let color: Color = active ? Palette.green : (group.contains { $0.status == .failed || $0.status == .conflict } ? .orange : .secondary)
                    stroke(layout.incomingRail(column), color: color, active: active, context: &context)
                    stroke(layout.outgoingRail(column), color: color, active: active && forwardingRunning, context: &context)
                }
                for (index, snapshot) in exits.enumerated() {
                    let color = linkColor(snapshot, isRunning: isRunning)
                    let active = isConfigured(snapshot)
                    stroke(layout.inbound(index), color: color, active: active, context: &context)
                    stroke(layout.outbound(index), color: color, active: active && forwardingRunning, context: &context)
                    guard allowsAnimation, let rate = currentRate(snapshot) else { continue }
                    let receive = rate.receivedBytesPerSecond > 0
                    let send = rate.sentBytesPerSecond > 0
                    receives = receives || receive
                    sends = sends || send
                    let offset = Double(snapshot.index) * 0.17
                    if receive {
                        columnReceives.insert(index % layout.columns)
                        particles(on: layout.incomingFlow(index), time: time, offset: offset, reverse: false, color: Palette.green, context: &context)
                        if forwardingRunning {
                            particles(on: layout.outgoingFlow(index), time: time, offset: offset + 0.3, reverse: false, color: Palette.green, context: &context)
                        }
                    }
                    if send {
                        columnSends.insert(index % layout.columns)
                        particles(on: layout.incomingFlow(index), time: time, offset: offset + 0.5, reverse: true, color: .cyan, context: &context)
                        if forwardingRunning {
                            particles(on: layout.outgoingFlow(index), time: time, offset: offset + 0.8, reverse: true, color: .cyan, context: &context)
                        }
                    }
                }
                // Shared trunks animate once per active column, rather than
                // drawing 128 overlapping flows on the same bus.
                for column in columnReceives {
                    particles(on: layout.upperFlow(column), time: time, offset: Double(column) * 0.13, reverse: false, color: Palette.green, context: &context)
                    if forwardingRunning {
                        particles(on: layout.lowerFlow(column), time: time, offset: Double(column) * 0.13 + 0.3, reverse: false, color: Palette.green, context: &context)
                    }
                }
                for column in columnSends {
                    particles(on: layout.upperFlow(column), time: time, offset: Double(column) * 0.13 + 0.5, reverse: true, color: .cyan, context: &context)
                    if forwardingRunning {
                        particles(on: layout.lowerFlow(column), time: time, offset: Double(column) * 0.13 + 0.8, reverse: true, color: .cyan, context: &context)
                    }
                }
                stroke(layout.system, color: forwardingRunning ? Palette.green : .secondary,
                       active: forwardingRunning, context: &context)
                if forwardingRunning && allowsAnimation {
                    if receives { particles(on: layout.system, time: time, offset: 0, reverse: false, color: Palette.green, context: &context) }
                    if sends { particles(on: layout.system, time: time, offset: 0.5, reverse: true, color: .cyan, context: &context) }
                }
            }
        }
    }

    private func isConfigured(_ snapshot: ExitSnapshot) -> Bool {
        isRunning && snapshot.status == .ready && snapshot.isUp != false
    }

    private func currentRate(_ snapshot: ExitSnapshot) -> PortTrafficRate? {
        currentPortRate(snapshot, isRunning: isRunning, rateForPort: rateForPort)
    }

    private func stroke(_ route: LinkRoute, color: Color, active: Bool, context: inout GraphicsContext) {
        context.stroke(route.path, with: .color(color.opacity(active ? 0.35 : 0.16)),
                       style: StrokeStyle(lineWidth: active ? 1.3 : 1, dash: active ? [] : [3, 4]))
    }

    private func particles(on route: LinkRoute, time: TimeInterval, offset: Double,
                           reverse: Bool, color: Color, context: inout GraphicsContext) {
        for index in 0..<2 {
            let progress = (time * 0.32 + offset + Double(index) * 0.5).truncatingRemainder(dividingBy: 1)
            let point = route.point(CGFloat(reverse ? 1 - progress : progress))
            let halo = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
            let dot = CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3)
            context.fill(Path(ellipseIn: halo), with: .color(color.opacity(0.12)))
            context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.9)))
        }
    }
}

private func currentPortRate(_ snapshot: ExitSnapshot, isRunning: Bool,
                             rateForPort: (Int) -> PortTrafficRate?) -> PortTrafficRate? {
    guard isRunning, snapshot.status == .ready, snapshot.isUp == true,
          let rate = rateForPort(snapshot.index), rate.isFresh(at: ProcessInfo.processInfo.systemUptime) else { return nil }
    return rate
}

private func linkColor(_ snapshot: ExitSnapshot, isRunning: Bool) -> Color {
    switch snapshot.status {
    case .failed, .conflict: return .orange
    case .ready: return isRunning && snapshot.isUp != false ? Palette.green : .secondary
    default: return .secondary
    }
}

private func statusSymbol(_ status: ExitStatus) -> String {
    switch status {
    case .disabled: return "circle.slash"
    case .pending: return "circle.dashed"
    case .creating, .checking: return "clock.arrow.circlepath"
    case .ready: return "checkmark.circle.fill"
    case .conflict, .failed: return "exclamationmark.triangle.fill"
    case .unconfigured: return "questionmark.circle"
    case .stopped: return "stop.circle"
    }
}

private struct PortDetailView: View {
    let snapshot: ExitSnapshot
    let rate: PortTrafficRate?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("出口 \(snapshot.index + 1)", systemImage: "network")
                .font(.system(size: 14, weight: .semibold))
            detail("接口", snapshot.interfaceName)
            detail("状态", snapshot.status.label)
            detail("IPv4", snapshot.address)
            detail("MAC", snapshot.mac)
            detail("掩码", snapshot.netmask)
            detail("网关", snapshot.gateway)
            Divider()
            detail("累计接收", formatBytes(snapshot.receivedBytes))
            detail("累计发送", formatBytes(snapshot.sentBytes))
            detail("当前 ↓", rate.map { formatRate($0.receivedBytesPerSecond) })
            detail("当前 ↑", rate.map { formatRate($0.sentBytesPerSecond) })
            if !snapshot.detail.isEmpty {
                Text(snapshot.detail).font(.system(size: 10)).foregroundStyle(.secondary).lineSpacing(3)
            }
        }
    }

    private func detail(_ title: String, _ value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
            Text(value ?? "—").font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}

private func formatRate(_ value: Double?) -> String {
    guard let value, value.isFinite, value >= 0 else { return "—" }
    if value < 1024 { return String(format: "%.0f B/s", value) }
    if value < 1024 * 1024 { return String(format: "%.1f KB/s", value / 1024) }
    if value < 1024 * 1024 * 1024 { return String(format: "%.1f MB/s", value / (1024 * 1024)) }
    return String(format: "%.1f GB/s", value / (1024 * 1024 * 1024))
}

private func formatBytes(_ value: UInt64?) -> String {
    guard let value else { return "—" }
    return ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .binary)
}
