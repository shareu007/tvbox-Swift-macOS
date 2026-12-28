import SwiftUI

@MainActor
struct ICloudSyncSettingsSection: View {
    @ObservedObject private var sync: CloudSyncService

    init(sync: CloudSyncService? = nil) { self.sync = sync ?? .shared }

    var body: some View {
        SectionCard(title: "iCloud 同步") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("同步历史记录与订阅", isOn: Binding(
                    get: { sync.isEnabled }, set: { sync.setEnabled($0) }))
                    .tint(.orange)
                    .disabled(!sync.isConfigured)
                Text("在使用同一 iCloud 账号的设备间同步观看历史、播放进度、点播订阅和直播订阅地址。删除记录也会同步。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("网盘登录凭据、下载文件和当前点播选择保留在本机。关闭同步会保留已有数据。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("开启后会关闭夸克网盘同步。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    if sync.isSyncing { ProgressView().controlSize(.small) }
                    Text(sync.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("立即同步") { Task { await sync.syncNow() } }
                        .disabled(!sync.isEnabled || !sync.isConfigured || sync.isSyncing)
                }
                if let date = sync.lastSyncAt {
                    Text("上次完成：\(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
    }
}
