# FinderDuo

qiangxu 自用的 macOS 双栏文件管理器，放在 Finder 旁边每天用。两栏各自可以是本地目录或某个 SFTP 连接的目录，栏间拖拽完成拷贝和移动，双击远程文件下载到缓存后用默认程序只读打开。

项目原名 Ferry，2026-10 改名 FinderDuo（提交 `b15e9ec`），仓库目录也已从 `~/Projects/ferry` 改为 `~/Projects/finderduo`。改名只改了产品名，代码里的模块名没动，见下面的命名一节。

## 首要价值

代码小、好读、好改。凡在「更多功能」和「更简单的代码」之间取舍，一律偏向后者。这是作者做这个项目的原因（想要一份自己随时能改的原生 Swift 代码），不是客套话。

算失败的几件事，即使功能能跑：

- 代码复杂到作者不愿意动手改。
- 传输丢数据。移动必须确认目标写成功后才删源，覆盖必须先问。
- 删除不可挽回。本地删除进废纸篓，远程删除和批量删除要明确确认。
- 安全上偷工。不许静默接受未知或变更的 host key，不许把密码明文落盘。
- Finder 同步拖慢或拖崩 app。轮询不能卡主线程，拿不到权限要安静降级，不反复弹窗。

明确不做：SFTP 以外的协议、顶部 tab 栏、远程文件编辑后自动传回、多级跳板链、ssh-agent、目录同步对比、Finder 的高级功能（标签、Quick Look、Spotlight 等）。

## 命令

```bash
swift build                 # 构建
swift test                  # 全部测试
swift run FinderDuo         # 从仓库根目录直接跑（图标路径相对 CWD）
scripts/make-app.sh         # 打包 dist/FinderDuo.app，ad-hoc 签名
scripts/pin-to-dock.sh      # 装进 /Applications 后，把它钉到 Dock 里 Finder 旁边
```

环境是 Command Line Tools 的 Swift 6.1.2，没有 Xcode，所以：

- 测试用 Swift Testing（`import Testing`、`@Test`、`#expect`），XCTest 不可用，不要写 XCTest。
- 没有 `.xcodeproj`，一切走 SPM。
- 仓库目录再搬家或改名后，`.build` 里的模块缓存会因绝对路径失效而报 `PCH was compiled with module cache path ...`，删掉 `.build/arm64-apple-macosx` 重新构建即可。

## 命名

| 名字 | 是什么 |
| --- | --- |
| `Ferry` | SPM 包名（`Package.swift`） |
| `FerryKit` | 核心库，不依赖 UI |
| `FerryApp` | SwiftUI 界面和应用层 |
| `FinderDuo` | 可执行 target，也是产品名、窗口标题、`.app` 名 |
| `icon/Ferry.icns` | 图标源文件，打包时拷成 `FinderDuo.icns` |

用户可见的地方一律写 FinderDuo。模块名保持 Ferry 前缀，除非作者明确要求整体改名，不要顺手改。

## 结构

```
Sources/FerryKit/
  Sources/     FileSource 协议 + LocalFileSource。本地和远程归一到这个协议
  SFTP/        SFTPSession（Citadel 封装，FileSource 的远程实现）、RemoteEntry、SFTPError
  Transfer/    TransferEngine（actor）：流式拷贝/移动/删除、递归合并、冲突、进度、取消
  Open/        FileOpenCoordinator（远程文件下载到缓存再打开）、CachePaths（LRU 上限 1 GiB）
  Security/    CredentialStore（Keychain）、KnownHostsStore、HostKeyFingerprint
  Stores/      FavoritesStore（连接元数据）、RecentsStore（按源分组的最近目录，可钉住）
  Models/      Favorite、RecentEntry、SourceRef
Sources/FerryApp/
  AppModel             组装所有依赖
  BrowserCoordinator   持有两个 PaneViewModel 和当前聚焦栏，接 ConnectionPool 和 TransferEngine
  PaneViewModel        单栏状态：当前源、路径、条目、选中
  ConnectionPool       按源缓存 SFTPSession，懒连接，两栏共享
  FinderSync           轮询 Finder 最前窗口目录（AppleScript，可注入，权限被拒则降级）
  AppIntegration       菜单栏图标、⌥Space 全局热键、开机启动、Services 菜单
  Views/               RootView、DualPaneView、PaneView、RecentsSidebar、ConnectView、RemoteFilePromise
Sources/FinderDuo/main.swift   入口
```

分层约定：两栏、传输引擎、recents 都只认 `FileSource`，不关心源是本地还是远程。新增文件操作先加到协议上，本地和远程各实现一份。

左栏是按源分组的 recents，兼做切换器：点击作用于当前聚焦的那一栏。旧版的「收藏」就是钉住的 recents。

## 运行时数据

| 位置 | 内容 |
| --- | --- |
| `~/Library/Application Support/FinderDuo/favorites.json` | 连接元数据，不含密码 |
| `~/Library/Application Support/FinderDuo/recents.json` | 最近目录，每个（源，来源）最多 25 条非钉住 |
| `~/Library/Application Support/FinderDuo/known_hosts` | 应用私有，不读写 `~/.ssh/known_hosts` |
| `~/Library/Caches/FinderDuo/` | 远程文件的打开缓存 |
| Keychain service `com.finderduo.sftp` | 密码 |

Bundle ID 是 `com.qiangxu.finderduo`。测试里这些路径都可注入，不要让测试碰真实目录或真实 Keychain 条目。

## SSH / SFTP 要点

- Citadel 锁在 `exact: "0.12.1"`，纯 Swift，不引 C 依赖（不换 libssh2）。升级前先跑 `Tests/FerryKitTests/*SpikeTests.swift`，它们固定了项目依赖的 API 行为。
- 认证只支持密码和未加密的 ed25519 私钥。RSA、带 passphrase 的私钥不支持，是 Citadel 的边界。
- Host key 是 TOFU：未知主机弹指纹确认，已知主机 key 变了直接拒绝。known_hosts 按 `host:port` 为键。
- ProxyJump 只支持一台跳板，两跳共用同一套凭证，两台主机各自校验 host key。`SSHClient.connect(to:)` 抛错是跳板的问题，`jump(to:)` 抛错是目标或转发的问题，靠调用位置区分。跳板 client 必须在目标使用期间保持存活。
- 分块读写：句柄 open 一次跨块持有。read 可能短读，按实际字节数推进 offset；读到空 buffer 即 EOF。
- 打开远程文件走独立的 SFTP 通道，不和目录浏览抢同一条。

## 测试

- 集成测试用 `Tests/FerryKitTests/Support/LoopbackSSHServer.swift`，在本机起 Citadel 的 SSH server（端口 0 自动分配），配 `TempDirSFTPDelegate` 以临时目录为根。不需要容器或真实服务器。
- 两跳测试起两台 loopback server，跳板那台 `allowDirectTCPIP: true`。Citadel 自带的 `DirectTCPIPForwardingDelegate` 会让测试进程崩溃，用同文件里的 `LoopbackForwardingDelegate`。
- 传输引擎的数据安全用例（符号链接、同源移动到自身、取消后清理）是出过事才补的，改 `TransferEngine` 时不要删。

## 文档

`docs/superpowers/` 下是历次设计和计划，按日期命名：

- `specs/`：三份设计文档（SFTP 客户端、ProxyJump、双栏文件管理器），目标、非目标、反目标都在里面。
- `plans/`：对应的实现计划。
- `notes/`：Citadel 的三份调研结论和一份冒烟清单。

这些是当时的记录，写于改名之前，里面的 `Ferry`、`swift run Ferry`、`Application Support/Ferry` 都是旧名，以本文件和代码为准。双栏那份设计里「同一时间只保持一个连接」的旧约束已作废，现在是连接池。

`.superpowers/` 是 SDD 执行过程的工作区，已 gitignore。

## 约定

- 提交信息用英文，conventional commits 风格（`feat(dnd): ...`、`fix(transfer): ...`）。
- 界面文案目前是混的：连接对话框（`ConnectView`）和 host key 确认框是英文，其余菜单、对话框是中文。新加的文案跟随所在界面的语言。
- 代码注释写「为什么」，尤其是绕过系统行为的地方（参考 `FerryMain.swift` 里用 `Window` 而不是 `WindowGroup` 的那段）。
- 文档里不写具体的服务器地址、跳板机域名和账号。
