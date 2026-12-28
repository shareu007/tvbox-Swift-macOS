# 夸克网盘同步

## 使用

手机、平板和电脑分别在 TVBox 中登录同一个夸克账号，然后打开“设置 → 夸克网盘同步 → 同步历史记录与订阅”。首次配置页也提供同步和账号管理入口，可以先恢复订阅，再选择需要使用的点播配置。

同步目录固定为 `TVBox/数据同步`，与 `TVBox/播放缓存` 分开。无需 Apple CloudKit 权限或另外部署服务器；iOS 安装仍需正常签名或侧载。

同步包括观看历史、剧集和播放进度、已保存的点播订阅列表、直播订阅地址。当前点播选择保留在本机，收到订阅后不会自动切换片源或中断播放。网盘 Cookie、阿里 Token、Gateway 凭据、下载文件、收藏、缓存均不上传。订阅地址可能包含访问参数；同步文件存储在自己的夸克账号中，没有额外的端到端加密，不应公开分享这个目录。

默认关闭。开启后合并本机与网盘内容；本机修改约五秒后上传，打开或回到 App 时检查同步，前台每分钟检查其他设备更新。可以点击“立即同步”，但不保证实时或后台同步。离线、登录失效、网盘空间不足等情况保留本机内容和待上传修改。

手机与电脑使用同一份 Swift 同步实现，直接访问夸克接口，不依赖电脑端内置 Gateway。两端分别登录即可，不需要复制电脑登录凭据。网页登录与手动完整 Cookie 输入均可用；同步需要包含稳定账号标识 `__uid` 的完整 Cookie。只有 `__puus` 时应重新登录或保存完整 Cookie。

开启夸克同步会关闭 iCloud 同步，开启 iCloud 也会关闭夸克同步，避免向两个服务同时同步。关闭同步保留本机和网盘已有数据。更新夸克登录凭据或检测到账号变更后暂停同步，重新开启表示同意把当前本机数据合并到所选账号。

## 文件与冲突处理

- 每个安装实例有独立写入标识。上传不可变的 `tvbox-sync-v1-<设备标识>-<版本标识>.json` 快照，不让两端覆盖同一个文件。读取所有设备的快照后按条目合并。
- 历史以来源和影片 ID 标识，订阅以规范化地址标识。冲突取最近一次修改，时间相同时用变更标识确定顺序；允许倒退播放进度。
- 删除保存墓碑；清空历史保存全局屏障，避免离线设备重新上传旧记录。不要手动编辑同步 JSON 或删除墓碑。
- 上传后重新下载并验证内容，确认成功后才尽力清理本安装实例已经读取并合并的旧快照。不删除其他设备快照、不清空同步目录、不操作播放缓存或其他用户文件。旧快照清理失败不影响数据合并。
- 两台新设备同时建目录时，如果产生重名目录，读取全部同名目录并选择稳定的上传位置，避免数据分散后相互不可见。
- 未识别的版本、损坏快照和账号不符的快照会阻止本轮同步，不覆盖或清理它们。单快照上限 8 MiB，单轮快照总量上限 64 MiB，最多读取 1,000 个同步文件。
- 网盘接口尚未提供本项目可用的原生 SDK，当前复用网页登录 Cookie 对应的 HTTP 接口；接口变化、风控或登录失效可能要求更新应用或重新登录。不会把上游诊断、Cookie、下载签名地址输出到日志。

本机状态位于 Application Support 的 `TVBox/QuarkSync/`。与 CloudKit 状态隔离，文件仅当前用户可读写并排除系统备份，iOS 同步状态与凭据启用数据保护。设备写入标识不随备份恢复到另一台设备。

## 开发验证

普通 XCTest 不访问真实夸克。测试涵盖双设备合并、并发上传、重名目录、进度回退、订阅和直播地址、离线删除与重启、清空历史、上传/回读失败、账号切换、登录更新、同步方式互斥、响应格式和分片签名。

真实账号联调为显式开启的测试，只上传合成记录，结束后按本次临时设备标识清理测试文件，不导入到本机历史或修改真实订阅。已有有效夸克登录后运行：

```sh
TEST_RUNNER_TVBOX_TEST_QUARK_SYNC=1 xcodebuild test \
  -project tvbox.xcodeproj -scheme tvbox-macOS \
  -derivedDataPath build/DerivedData -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  -only-testing:tvbox-macOSTests/QuarkSyncTests/testRealQuarkUploadDownloadAndTwoWritersWhenExplicitlyEnabled
```

首次联调发现网页账号接口采用 `success` 响应且不返回 `uid`，不能套用网盘接口的 `code/status` 格式。已用合成响应锁定回归，并在服务器验证登录成功后使用账号 Cookie `__uid`，避免误把轮换的会话 Cookie 当作账号。

参考：[夸克文件上传能力](https://github.com/quark-clouddrive/quarkclouddrive_offical/blob/main/skills/quarkclouddrive/references/file-upload.md)、[现有网页登录与 HTTP 接口实现](https://github.com/Cp0204/quark-auto-save/blob/main/quark_auto_save.py)、[Foundation 网络响应流](https://developer.apple.com/documentation/foundation/urlsession/bytes(for:delegate:))。
