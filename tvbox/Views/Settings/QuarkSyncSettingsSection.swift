import SwiftUI

@MainActor
struct QuarkSyncSettingsSection: View {
    @ObservedObject private var sync: CloudSyncService
    @State private var showAccount = false

    init(sync: CloudSyncService? = nil) { self.sync = sync ?? .quark }

    var body: some View {
        SectionCard(title: "夸克网盘同步") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("同步历史记录与订阅", isOn: Binding(
                    get: { sync.isEnabled }, set: { sync.setEnabled($0) }))
                    .tint(.orange)
                Text("手机和电脑登录同一夸克账号，自动合并观看历史、播放进度、点播订阅和直播订阅地址。删除记录也会同步。")
                    .font(.caption).foregroundStyle(.secondary)
                Label("同步目录：TVBox/数据同步", systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary)
                Text("打开 App 时同步；修改后约 5 秒上传，前台每分钟检查更新。网盘凭据、下载文件和缓存保留在本机。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("开启后会关闭 iCloud 同步。账号变更后需重新开启；关闭同步保留本机和云端数据。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("登录 / 管理夸克账号") { showAccount = true }
                HStack {
                    if sync.isSyncing { ProgressView().controlSize(.small) }
                    Text(sync.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("立即同步") { Task { await sync.syncNow() } }
                        .disabled(!sync.isEnabled || sync.isSyncing)
                }
                if let date = sync.lastSyncAt {
                    Text("上次完成：\(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .sheet(isPresented: $showAccount) {
            NavigationStack {
                CloudDriveSettingsView()
                    .toolbar { Button("完成") { showAccount = false } }
            }
            #if os(macOS)
            .frame(minWidth: 600, minHeight: 560)
            #endif
        }
    }
}
