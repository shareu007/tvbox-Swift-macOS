# iCloud 同步

没有 CloudKit 签名权限时，可以使用[夸克网盘同步](quark-sync.md)。两种同步方式互斥，切换时保留本机内容。

## 使用

在支持 iCloud 的签名版本中，打开“设置 → iCloud 同步 → 同步历史记录与订阅”。新设备也可以在首次配置页开启同步，再从菜单中选择恢复的点播订阅。

同步观看历史、剧集和播放进度、已保存的点播订阅列表及直播订阅地址。设备须登录同一 iCloud 账号，并允许 TVBox 使用 iCloud。当前点播配置由各设备自行选择，收到订阅不会自动切换片源或中断播放。

同步默认关闭。开启后合并本机与云端内容；删除单条历史、清空历史和删除订阅也会同步。离线修改保存在本机，回到前台或联网后重试，也可点击“立即同步”。前台每分钟检查云端变化，本机修改合并等待约五秒后上传，不保证后台或实时到达。

关闭同步保留本机和云端已有数据。切换 iCloud 账号会暂停同步，需要确认账号后重新开启；重新开启表示同意把当前本机内容合并到所选账号。

网盘 Cookie、阿里 Token、Spider Gateway 凭据、下载文件、收藏和缓存不参与同步。订阅 URL 本身可能含访问参数，只有开启同步后才上传到自己的 CloudKit 私有数据库。日志不输出 URL、凭据或账号标识。

## 签名与容器配置

默认 macOS 包为 ad-hoc 签名，不具备 CloudKit 权限。普通构建继续使用本机存储，设置显示“当前版本未启用 iCloud”。仅登录系统 iCloud 账号不能给 ad-hoc 应用补上 Apple 授权。

1. 在 Apple Developer 账号中注册 iOS、macOS 两个 App ID，启用 iCloud / CloudKit，并关联同一开发团队的同一个 CloudKit 容器。
2. 将 [iCloud 签名模板](../Config/Templates/Signing.iCloud.example.xcconfig) 复制为忽略提交的 `Config/Local/Signing.xcconfig`，替换 Team、两个 Bundle ID 和容器标识。已有文件应合并配置，保留自己的信息。
3. 运行 `xcodegen generate`，在 Xcode 中确认两个目标的团队、自动签名、容器和描述文件有效。模板中的 `Apple Development` 用于开发验证；分发时选择相应分发证书与描述文件。
4. 用有效 Apple 签名在两台设备上运行，分别开启同步，验证订阅恢复、续播、离线修改和删除。
5. 分发正式版本前，将开发环境创建的 `TVBoxSyncItem` 类型及 `payload`（Bytes）字段部署到 CloudKit Production。开发与生产数据库相互隔离，需分别验证。

`TVBOX_ICLOUD_ENABLED` 控制功能可用性，`TVBOX_ICLOUD_CONTAINER` 指定共享容器，平台对应的 iCloud entitlements 由模板选择。默认构建不申请受限权限。SwiftData 明确保留本地配置，不因增加 entitlement 而自动同步收藏或缓存。

macOS iCloud 版本须通过 Xcode 归档、导出并保留 Apple 签名和描述文件。`package_mac.sh` 会在重新签名之前拒绝 iCloud 构建，避免剥离有效权限后生成不能同步的包；普通 ad-hoc 打包保留。

## 合并和存储

- CloudKit 私有数据库使用 `TVBoxUserSyncV1` 区域。进程内保存变更令牌，轮询读取增量；重新启动后重建云端快照。
- 历史以来源和影片 ID 标识，订阅以规范化 URL 标识，避免设备 UUID 不同造成重复。冲突取最近修改版本，不取最大播放秒数，允许回退进度。
- 删除保留墓碑。清空历史还保存全局屏障，阻止离线设备上传此前未见过的旧历史。
- 待同步版本和最后应用的本机快照持久化保存。上传检查服务器 change tag，冲突后合并重试。上传失败不修改已确认的云端快照，不丢弃待同步数据。
- 异步读取、上传前后重新检查本机修改，防止覆盖等待网络期间的新进度。切换账号时重置区域缓存，并在导入和上传前复核账号。
- 本机数据仍使用 SwiftData 和私有设置文件。同步状态位于 Application Support 的 `TVBox/CloudSync/state.json`，仅当前用户可读写，不进入系统备份，iOS 启用数据保护。

## 验证

macOS 构建和 46 项相关 XCTest 通过，覆盖双设备合并、进度回退、订阅去重、离线删除及重启、清空历史、网络期间的新修改、账号切换、关闭同步、损坏状态、落盘失败重试、SwiftData / 私有设置适配、上传记录复制，以及订阅删除后的启动迁移和原有配置流程。

设置卡片按 360、960 点宽度渲染检查，图像和测试结果位于 `build/DerivedData`。测试使用模拟云端和合成数据，未向真实 iCloud 上传。

本机没有有效 Apple 签名身份，真实双设备 CloudKit 同步尚未验证。iOS 构建尝试因 Xcode 缺少 iOS 平台及模拟器目标而未能执行。未安装或替换本机应用。

参考：[Apple CloudKit](https://developer.apple.com/documentation/cloudkit)、[区域增量读取](https://developer.apple.com/documentation/cloudkit/ckfetchrecordzonechangesoperation)、[保存冲突检查](https://developer.apple.com/documentation/cloudkit/ckmodifyrecordsoperation/recordsavepolicy/ifserverrecordunchanged)。
