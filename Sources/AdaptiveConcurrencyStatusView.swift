import SwiftUI

/// 设置页 → 下载引擎 → 并发：自适应并发的实时状态（当前值 / 安全上限 / 冷却）
struct AdaptiveConcurrencyStatusView: View {
    @ObservedObject private var runner = SegmentRunner.shared

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            VStack(alignment: .leading, spacing: 6) {
                if !runner.adaptiveSnapshot.enabled {
                    Text("自适应并发未开启（当前使用上方固定并发值；开启并保存后此处显示实时状态）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if let g = runner.adaptiveSnapshot.global {
                        layerRow(title: "全局", layer: g, now: context.date)
                    }
                    if !runner.adaptiveSnapshot.jobs.isEmpty {
                        Text("每任务")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(runner.adaptiveSnapshot.jobs) { layer in
                            layerRow(title: layer.label, layer: layer, now: context.date)
                        }
                    }
                    if !runner.adaptiveSnapshot.hosts.isEmpty {
                        Text("按站点（host）")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(runner.adaptiveSnapshot.hosts.prefix(8)) { layer in
                            layerRow(title: layer.label, layer: layer, now: context.date)
                        }
                        if runner.adaptiveSnapshot.hosts.count > 8 {
                            Text("另有 \(runner.adaptiveSnapshot.hosts.count - 8) 个站点")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("活跃请求：\(runner.adaptiveSnapshot.activeRequests)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            runner.refreshAdaptiveStatus()
        }
    }

    private func layerRow(title: String, layer: AdaptiveLayerInfo, now: Date) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Text("当前 \(layer.current) / 安全 \(safeText(layer))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(statusText(layer, now: now))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(statusColor(layer, now: now))
                .lineLimit(1)
        }
    }

    private func safeText(_ layer: AdaptiveLayerInfo) -> String {
        if let safe = layer.safe { return "\(safe)" }
        return "未学(\(layer.cap))"
    }

    private func statusText(_ layer: AdaptiveLayerInfo, now: Date) -> String {
        if let cool = layer.cooldownUntil, cool > now {
            let left = Int(ceil(cool.timeIntervalSince(now)))
            return "冷却中 \(max(1, left))s"
        }
        if let safe = layer.safe, layer.current > safe {
            return "探测中"
        }
        if let probe = layer.nextProbeAt, probe > now, layer.current < layer.cap {
            if let safe = layer.safe, layer.current >= safe {
                let left = Int(ceil(probe.timeIntervalSince(now)))
                return "稳定 · 下次探测 \(max(1, left))s"
            }
        }
        if layer.current >= layer.cap {
            return "已达上限"
        }
        return "稳定"
    }

    private func statusColor(_ layer: AdaptiveLayerInfo, now: Date) -> Color {
        if let cool = layer.cooldownUntil, cool > now { return .orange }
        if let safe = layer.safe, layer.current > safe { return .blue }
        if layer.current >= layer.cap { return .green }
        return .secondary
    }
}
