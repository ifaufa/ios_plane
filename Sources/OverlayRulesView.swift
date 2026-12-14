import SwiftUI

/// 已屏蔽元素管理：按站点清除 / 全部清空
struct OverlayRulesView: View {
    @State private var hosts: [(host: String, count: Int)] = OverlayRulesStore.hosts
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
                Section {
                    ForEach(hosts, id: \.host) { row in
                        HStack {
                            Text(row.host)
                                .lineLimit(1)
                            Spacer()
                            Text("\(row.count) 条")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("清除", role: .destructive) {
                                OverlayRulesStore.removeAll(host: row.host)
                                hosts = OverlayRulesStore.hosts
                                DiagnosticsLog.write("[悬浮窗] 已清除站点规则 " + row.host
                                                     + "（" + String(row.count) + " 条）")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                } header: {
                    Text("按站点")
                } footer: {
                    Text("规则按站点（host）保存，同站不同页面共用；清除后刷新页面即可恢复显示。")
                }

                Section {
                    Button("全部清空", role: .destructive) {
                        showClearAll = true
                    }
                }
            }
        }
        .navigationTitle("已屏蔽的元素")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            hosts = OverlayRulesStore.hosts
            OverlayRulesStore.purgeLegacy()
        }
        .confirmationDialog("清空全部屏蔽规则？", isPresented: $showClearAll, titleVisibility: .visible) {
            Button("全部清空", role: .destructive) {
                OverlayRulesStore.clearAll()
                hosts = OverlayRulesStore.hosts
                DiagnosticsLog.write("[悬浮窗] 已清空全部站点规则")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空后所有站点被屏蔽的元素都会恢复显示。")
        }
    }
}
