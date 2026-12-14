import SwiftUI

/// 已屏蔽元素管理：按站点展开、逐条删除、全部清空
struct OverlayRulesView: View {
    @State private var hosts: [(host: String, count: Int)] = OverlayRulesStore.hosts
    @State private var rules: [String: [String]] = OverlayRulesStore.all
    @State private var showClearAll = false

    var body: some View {
        List {
            if hosts.isEmpty {
                Section {
                    Text("还没有屏蔽任何元素")
                        .foregroundStyle(.secondary)
                    Text("在浏览器工具栏点「眼睛」进入点选模式，点一下页面上的浮窗即可屏蔽。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(hosts, id: \.host) { row in
                    Section {
                        ForEach(rules[row.host] ?? [], id: \.self) { signature in
                            HStack {
                                Text(signature)
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                Button("删除", role: .destructive) {
                                    OverlayRulesStore.remove(signature: signature, host: row.host)
                                    refresh()
                                    DiagnosticsLog.write("[悬浮窗] 删除规则 " + signature + " @" + row.host)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        Button("清除本站全部（\(row.count) 条）", role: .destructive) {
                            OverlayRulesStore.removeAll(host: row.host)
                            refresh()
                        }
                    } header: {
                        Text(row.host)
                    }
                }

                Section {
                    Button("全部清空", role: .destructive) { showClearAll = true }
                } footer: {
                    Text("规则按站点（host）保存，同站不同页面共用；删除或清空后刷新页面即可恢复显示。")
                }
            }
        }
        .navigationTitle("已屏蔽的元素")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            OverlayRulesStore.purgeLegacy()
            refresh()
        }
        .confirmationDialog("清空全部屏蔽规则？", isPresented: $showClearAll, titleVisibility: .visible) {
            Button("全部清空", role: .destructive) {
                OverlayRulesStore.clearAll()
                refresh()
                DiagnosticsLog.write("[悬浮窗] 已清空全部站点规则")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空后所有站点被屏蔽的元素都会恢复显示。")
        }
    }

    private func refresh() {
        hosts = OverlayRulesStore.hosts
        rules = OverlayRulesStore.all
    }
}

/// 层叠元素列表：用于"点不到"的浮窗（pointer-events:none / 被遮挡等）
struct OverlayFixedListSheet: View {
    let items: [WebSnifferBrowser.OverlayChainLevel]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("当前页面没有可列的固定层（可能尚未加载完成）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    Button {
                        onPick(item.signature)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.label)
                                    .lineLimit(1)
                                Text("\(item.width)×\(item.height)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "plus.circle")
                        }
                    }
                }
            }
            .navigationTitle("从层叠列表选择")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
