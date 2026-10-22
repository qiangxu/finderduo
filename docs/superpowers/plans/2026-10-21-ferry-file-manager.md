# Ferry 双栏文件管理器 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把 Ferry 从只读单栏 SFTP 浏览器重写成单窗口、双栏、本地远程通吃、能在栏间及与外部 app 之间搬文件的文件管理器，左栏是按源分组的 recents 兼切换器。

**Architecture:** 引入统一的 `FileSource` 抽象（本地 `FileManager` 与远程 `SFTPSession` 两实现），其上叠一个按源缓存会话的连接池、一个分块流式的传输引擎、一个 recents 存储、每栏一个 `PaneViewModel`、一个持两栏与焦点的协调者，以及一个读 Finder 的 AppleScript 封装。旧的单会话 `SessionViewModel` 拆解，单栏视图淘汰。

**Tech Stack:** Swift 6 / SwiftUI / Citadel SFTP（SwiftNIO）/ Swift Testing（@Test/#expect）/ SPM，macOS 14+，非沙盒 ad-hoc 签名。

**Spec:** docs/superpowers/specs/2026-10-21-ferry-file-manager-design.md

## Global Constraints

- 平台 macOS 14+，Swift + SwiftUI，SFTP 走 Citadel，SPM；非沙盒、ad-hoc 签名，不上架。
- 单窗口。连接池 / RecentsStore / 协调者 / FinderSync 按单窗口拥有设计，不做 app 级多窗口共享。
- 传输一律分块流式，任何文件都不整体读进内存。
- 测试用 Swift Testing（`@Test` / `#expect` / `#require`），不用 XCTest。远程相关测试复用现有 `Tests/FerryAppTests/Support` 里的 `LoopbackSSHServer` / `TempDirSFTPDelegate`。
- 提交信息结尾加一行：`Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>`。
- 删除：本地走 `FileManager.trashItem`（进废纸篓），远程 `rm` / 递归删，均删前确认（确认是 UI 层，引擎层只执行）。
- 移动=拷贝成功后才删源；同源移动走 rename；覆盖冲突默认问（跳过/替换/两者都留），绝不删整个目标目录。
- 软链按解析后的目标类型导航；拷贝默认解引用。
- 在新分支 `sdd/ferry-file-manager` 上做，不保留经典单栏模式。

## Review Focus

- 跨源移动中途失败：目标写了一半就断网/报错时，源文件绝不能已被删。→ 测在 Task 8。
- 目录拷进已存在同名目录：目标目录里原有、与源不冲突的文件必须原样保留，绝不因「替换」被整体删掉。→ 测在 Task 8。
- 指向目录的软链：必须能当目录点进去，而不是被当文件去下载。→ 测在 Task 2、Task 3、Task 4。
- 每源一会话下的 host key 变更：懒连接某远程源时，已知 key 变了要拒连告警，未知 key 要走 TOFU 确认。→ 测在 Task 6。
- Finder 频繁切目录：Finder 来源的 recents 大量涌入时，不能把用户在 Ferry 里自己走过的 recents 或钉住项挤掉。→ 测在 Task 5。
- 大文件传输：分块读写全程不 OOM；传输被取消时目标处的半成品要清掉。→ 测在 Task 1（可行性）、Task 9（取消清理）。

---

### Task 1: Spike — Citadel 分块 offset 读写可行性

**Files:**
- Test: `Tests/FerryKitTests/ChunkedSFTPSpikeTests.swift`
- Create: `docs/superpowers/notes/chunked-sftp-findings.md`

**Interfaces:**
- Produces: 一份结论，确定远程分块读写的最终 API 形状（持久文件句柄 + 带 offset 的 read/write，还是每块重开），供 Task 4 的 `FileSource` 流式接口定型；以及写入时创建/截断的语义。

- [ ] **Step 1: 写一个 spike 测试**，对着 loopback 服务器：打开一个已知内容的远程文件，分两次各读一段（offset 0 取前半、offset=半长取后半），拼起来等于整文件；再分两块写一个新远程文件（先 offset 0 写一截、再 offset=截长写下一截），回读等于预期。

```swift
@Test func spike_chunkedRead_offsetSegmentsReassemble() async throws { /* 断言两段拼接 == 原文 */ }
@Test func spike_chunkedWrite_offsetSegmentsPersist() async throws { /* 分块写后回读 == 预期 */ }
```

- [ ] **Step 2: 跑测试**。`swift test --filter ChunkedSFTPSpikeTests`。记录 Citadel 实际暴露的 read/write 签名、是否需要跨块持有打开的文件句柄、写时如何创建/截断。
- [ ] **Step 3: 写结论**到 `chunked-sftp-findings.md`：最终远程流式读写 API 形状（句柄生命周期、offset/length 约束、EOF 表达），并指出 Task 4 的 `FileSource` 读写方法据此定型。若 Citadel 不支持带 offset 的分块读写，在此记下退路（整文件但边读边落盘到临时文件的折中），标记为需回到设计。
- [ ] **Step 4: Commit**。

---

### Task 2: RemoteEntry 支持软链，list 解析软链目标类型

**Files:**
- Modify: `Sources/FerryKit/SFTP/RemoteEntry.swift`
- Modify: `Sources/FerryKit/SFTP/SFTPSession.swift`（`list` 的类型判定）
- Modify: `Tests/FerryAppTests/Support`（给 `TempDirSFTPDelegate` 加一个软链条目以便测）
- Test: `Tests/FerryKitTests/RemoteEntrySymlinkTests.swift`、`Tests/FerryAppTests/SFTPSymlinkTests.swift`

**Interfaces:**
- Produces: `RemoteEntry` 新增 `var isSymlink: Bool` 与 `var resolvedIsDirectory: Bool`（非软链时 == `isDirectory`；软链时为目标是否目录）。导航一律用 `resolvedIsDirectory`。`SFTPSession.list` 对 0o120000 的条目标 `isSymlink=true` 并解析目标类型（对目标 stat/realpath，解析失败则 `resolvedIsDirectory=false`）。

- [ ] **Step 1: 写失败测试**：构造一个权限位为符号链接、指向目录的条目，`resolvedIsDirectory == true`、`isSymlink == true`；指向文件的软链 `resolvedIsDirectory == false`；普通目录 `isSymlink == false && resolvedIsDirectory == true`。SFTP 侧：loopback 服务器上摆一个指向目录的软链，`list` 后该条目 `resolvedIsDirectory == true`。
- [ ] **Step 2: 跑测试确认失败**（字段不存在 / 软链被当文件）。
- [ ] **Step 3: 实现**：给 `RemoteEntry` 加字段与解码兼容；`SFTPSession.list` 识别软链并解析目标类型；给 `TempDirSFTPDelegate` 增加返回一个软链条目的能力。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 3: FileSource 协议 + LocalFileSource

**Files:**
- Create: `Sources/FerryKit/Sources/FileSource.swift`
- Create: `Sources/FerryKit/Sources/LocalFileSource.swift`
- Test: `Tests/FerryKitTests/LocalFileSourceTests.swift`

**Interfaces:**
- Produces:
  - `protocol FileSource: Sendable` with async: `list(_ path:String) throws -> [RemoteEntry]`、`homeDirectory() throws -> String`、`makeDirectory(_ path:String) throws`、`remove(_ path:String, isDirectory:Bool) throws`（目录递归）、`rename(_ from:String, to:String) throws`，以及 Task 1 定型的分块读写方法（形如 `fileSize(_:) -> Int`、`readChunk(_ path:,offset:Int,length:Int) -> Data`、`writeChunk(_ path:,offset:Int,data:Data)`，首块 offset 0 创建并截断；具体签名以 Task 1 结论为准）。
  - `LocalFileSource: FileSource`，用 `FileManager`；`remove` 本地走 `trashItem`（不是 `removeItem`）；支持 `showHidden: Bool` 过滤点文件。
- Consumes: Task 2 的 `RemoteEntry`（本地条目也用它，含软链字段）。

- [ ] **Step 1: 写失败测试**（临时目录里）：`list` 返回目录内容且目录项排前；`showHidden=false` 时 `.` 开头文件被过滤、`=true` 不过滤；`makeDirectory` 后能 list 到；`rename` 改名生效；`remove` 让文件消失且进了废纸篓（断言原路径不存在）；分块写一个文件再分块读回等于原数据；指向目录的本地软链 `resolvedIsDirectory == true`；`list("/")` 和 `/Volumes` 可列。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** `FileSource` 协议与 `LocalFileSource`。删除用 `FileManager.default.trashItem(at:resultingItemURL:)`。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 4: SFTPSession 补齐文件操作并符合 FileSource（含分块流式）

**Files:**
- Modify: `Sources/FerryKit/SFTP/SFTPSession.swift`
- Test: `Tests/FerryAppTests/SFTPFileOpsTests.swift`

**Interfaces:**
- Produces: `SFTPSession: FileSource`，新增 `makeDirectory`、`rename`、`remove`（文件 `rm`、目录递归）、Task 1 定型的分块 `readChunk`/`writeChunk`/`fileSize`。旧的整文件 `download`/`upload` 由分块实现替代（`FileOpenCoordinator` 改调分块读到本地缓存）。
- Consumes: Task 1 结论、Task 3 的 `FileSource` 协议。

- [ ] **Step 1: 写失败测试**（loopback）：`makeDirectory` 后可 list；`rename` 生效；`remove` 文件后 list 不含它；递归 `remove` 一个非空目录成功；分块读一个较大文件（比如 1MB，由 delegate 提供）按多块拼接 == 原内容；分块写入后回读 == 预期。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现**这些方法并让 `SFTPSession` 符合 `FileSource`；把 `FileOpenCoordinator` 的下载改走分块。
- [ ] **Step 4: 跑测试确认通过**（含既有 `FileOpenCoordinatorTests` 仍绿）。
- [ ] **Step 5: Commit**。

---

### Task 5: RecentsStore + 模型（含 Finder/Ferry 分段与迁移）

**Files:**
- Create: `Sources/FerryKit/Models/SourceRef.swift`、`Sources/FerryKit/Models/RecentEntry.swift`
- Create: `Sources/FerryKit/Stores/RecentsStore.swift`
- Test: `Tests/FerryKitTests/RecentsStoreTests.swift`

**Interfaces:**
- Produces:
  - `enum SourceRef: Hashable, Codable, Sendable { case local; case favorite(UUID) }`
  - `enum RecentOrigin: String, Codable, Sendable { case ferry, finder }`
  - `struct RecentEntry: Codable, Equatable, Identifiable, Sendable { var id:UUID; var source:SourceRef; var path:String; var displayName:String; var lastVisited:Date; var pinned:Bool; var origin:RecentOrigin }`
  - `struct RecentsStore { let fileURL:URL; func load() throws -> [RecentEntry]; func upsert(source:SourceRef, path:String, origin:RecentOrigin, now:Date) throws -> [RecentEntry]; func setPinned(_ id:UUID, _ pinned:Bool) throws -> [RecentEntry]; func remove(_ id:UUID) throws -> [RecentEntry]; func migratePins(from favorites:[Favorite]) throws -> [RecentEntry] }`。默认文件 `~/Library/Application Support/Ferry/recents.json`。
  - 上限常量：每个 `(source, origin)` 组合保留最近 `recentsCapPerSourceOrigin` 条非钉住（默认 25），分别淘汰；钉住项不计上限、不淘汰。
- Consumes: `Favorite`（迁移其 `bookmarks` 为该 favorite 源下 `pinned` 的 ferry-origin 条目）。

- [ ] **Step 1: 写失败测试**：`upsert` 同 `(source,path)` 去重并更新 `lastVisited`；同一 `(source,origin)` 超上限淘汰最久的非钉住项；`origin=.finder` 大量 upsert 不减少同源 `.ferry` 条目数（分段淘汰）；`setPinned` 后该项不再被淘汰；`migratePins` 把一个带两个 bookmarks 的 favorite 变成两条 pinned 条目，source 为该 favorite。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** 模型与 store。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 6: ConnectionPool（按源的会话管理，吸收旧 connect 逻辑）

**Files:**
- Create: `Sources/FerryApp/ConnectionPool.swift`
- Test: `Tests/FerryAppTests/ConnectionPoolTests.swift`

**Interfaces:**
- Produces: `@MainActor final class ConnectionPool { init(favorites:()->[Favorite], knownHosts:KnownHostsStore, credentials:CredentialStore, confirmHostKey:@escaping @Sendable (String,Int,String) async -> Bool, connector:SessionViewModel.Connector = default); func source(for ref:SourceRef) async throws -> FileSource; func disconnectAll() async }`。`local` 返回共享 `LocalFileSource`；`favorite(id)` 懒连接并缓存一个 `SFTPSession`，之后复用；TOFU/Keychain/跳板逻辑从旧 `SessionViewModel.connect` 平移过来。
- Consumes: Task 3/4 的 `FileSource`、Task 5 的 `SourceRef`、现有 `TOFUHostKeyValidator`/`KnownHostsStore`/`CredentialStore`。

- [ ] **Step 1: 写失败测试**（loopback）：`source(for:.local)` 立即返回；同一 favorite 两次 `source(for:)` 返回同一会话（连接器只被调一次）；两个不同 favorite 各得一个会话、并存可用；host key 被拒时抛错；未知 key 走 confirm 回调。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** `ConnectionPool`，迁移 connect 逻辑（含 initialPath/HOME 落地）。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 7: PaneViewModel（单栏状态 + 导航 + 记 recents）

**Files:**
- Create: `Sources/FerryApp/PaneViewModel.swift`
- Test: `Tests/FerryAppTests/PaneViewModelTests.swift`

**Interfaces:**
- Produces: `@MainActor final class PaneViewModel: ObservableObject` with `@Published source:SourceRef`、`currentPath:String`、`entries:[RemoteEntry]`、`selection:Set<String>`、`state`（复用 `SessionState`）、`errorMessage:String?`。方法 `open(source:SourceRef, path:String?) async`（path 为 nil 取该源默认落地点）、`navigate(to:) async`、`goUp() async`、`openEntry(_ :RemoteEntry) async`（目录按 `resolvedIsDirectory` 进目录；本地文件走 `NSWorkspace`，远程文件走 `FileOpenCoordinator`）。导航成功后调 `RecentsStore.upsert(origin:.ferry)`。
- Consumes: Task 6 `ConnectionPool`、Task 5 `RecentsStore`、Task 2 `RemoteEntry.resolvedIsDirectory`。沿用 generation-token 丢弃过期异步结果的模式。

- [ ] **Step 1: 写失败测试**（loopback + 临时本地目录）：`open` 一个远程源落定并 list；`navigate` 进子目录后 `currentPath`/`entries` 更新且 recents 多一条 ferry-origin；`goUp` 回父目录；`openEntry` 对软链目录进入而非下载；失败导航保持 state=connected 并置 errorMessage（平移现有行为）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** `PaneViewModel`。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 8: TransferEngine 核心操作（拷/移/删/建/改名，合并与覆盖）

**Files:**
- Create: `Sources/FerryKit/Transfer/TransferEngine.swift`、`Sources/FerryKit/Transfer/TransferModels.swift`
- Test: `Tests/FerryKitTests/TransferEngineTests.swift`

**Interfaces:**
- Produces:
  - `enum ConflictResolution { case skip, replace, keepBoth }`
  - `struct TransferModels`：`enum TransferKind { case copy, move }`、`struct TransferRequest { var kind:TransferKind; var items:[String]; var source:FileSource; var destination:FileSource; var destinationDir:String }`。
  - `actor TransferEngine { init(resolveConflict:@escaping (String) async -> ConflictResolution); func run(_ req:TransferRequest) async throws; func delete(paths:[String], on src:FileSource) async throws; func makeDirectory(_ path:String, on:FileSource) async throws; func rename(_ from:String, to:String, on:FileSource) async throws }`。
  - 语义：拷贝文件分块流式；拷贝目录递归合并（先建目标目录，逐项进，目标已存在的子目录就进去合并，不删它）；叶子文件撞名调 `resolveConflict`（replace 覆盖该文件，keepBoth 改名，skip 跳过）；move = 拷贝整项成功后才删源；同源 move 直接 `rename`。
- Consumes: Task 3/4 的 `FileSource`。

- [ ] **Step 1: 写失败测试**（两个临时本地 `LocalFileSource` 互为源/目标，覆盖 Review Focus）：
  - 拷贝单文件到空目标，内容一致。
  - 拷贝目录到已存在同名目录：目标里原有的、源没有的文件仍在（合并，不被删）。
  - 覆盖撞名文件选 `replace`：只该文件被换，同目录其他文件不动。选 `skip`：目标保持原样。
  - 跨源 move 成功后源项消失、目标项在。
  - 跨源 move 若目标写入中途抛错（注入一个会在第二块写失败的假 `FileSource`），源项必须仍在（未被删）。
  - 同源 move 走 rename（注入的假源记录到 `rename` 被调用而非逐字节拷贝）。
  - `delete` 批量删多项。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** `TransferEngine` 核心。move 的删源严格在整项拷贝 `try` 成功之后。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 9: TransferEngine 进度、队列、远程↔远程中转、取消

**Files:**
- Modify: `Sources/FerryKit/Transfer/TransferEngine.swift`、`Sources/FerryKit/Transfer/TransferModels.swift`
- Test: `Tests/FerryKitTests/TransferProgressTests.swift`、`Tests/FerryAppTests/TransferRelayTests.swift`

**Interfaces:**
- Produces: 进度上报（`struct TransferProgress { var completedBytes:Int; var totalBytes:Int; var currentItem:String }`，通过 `AsyncStream<TransferProgress>` 或注入的 `@Sendable (TransferProgress)->Void` 回调）；多请求串行队列；取消（`func cancel()`，取消后清理目标处半成品）；远程↔远程跨主机通过本机把下载块直接喂给上传块（不落整文件）。
- Consumes: Task 8 的核心、Task 4 的远程分块读写。

- [ ] **Step 1: 写失败测试**：进度回调的 `completedBytes` 单调不减且最终等于 `totalBytes`；两个请求入队按序完成；取消一个进行中的大拷贝后，目标处的半成品文件被清掉；远程↔远程（loopback 既当源又当目标，两条会话）拷贝一个文件内容一致且未在内存里存整文件（以分块调用次数 > 1 断言走了分块）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** 进度/队列/取消/中转。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 10: BrowserCoordinator（两栏 + 焦点 + 连线各服务）

**Files:**
- Create: `Sources/FerryApp/BrowserCoordinator.swift`
- Test: `Tests/FerryAppTests/BrowserCoordinatorTests.swift`

**Interfaces:**
- Produces: `@MainActor final class BrowserCoordinator: ObservableObject { let left:PaneViewModel; let right:PaneViewModel; @Published var focused: PaneSide /* .left/.right */; let pool:ConnectionPool; let recents:RecentsStore; let transfer:TransferEngine; func openInFocusedPane(source:SourceRef, path:String?) async; func transferDropped(items:[String], from:PaneSide?, externalURLs:[URL], to:PaneSide, move:Bool) async; func newFolderInFocused() async; func deleteSelectedInFocused() async; func renameInFocused(_ path:String, to:String) async }`。
- Consumes: Task 6/7/5/8/9。

- [ ] **Step 1: 写失败测试**：切换 `focused`；`openInFocusedPane` 作用在当前焦点栏；一次 pane→pane 投放触发 `TransferEngine.run` 把项搬到目标栏目录（用两个本地源验证目标目录多出文件）；`deleteSelectedInFocused` 删掉焦点栏选中项。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** `BrowserCoordinator`。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 11: FinderSync（AppleScript 读 Finder + 轮询 + 权限降级）

**Files:**
- Create: `Sources/FerryApp/FinderSync.swift`
- Test: `Tests/FerryAppTests/FinderSyncTests.swift`

**Interfaces:**
- Produces: `protocol FinderQuerying: Sendable { func frontWindowTarget() throws -> String?; func allWindowTargets() throws -> [String] }`（真实实现 `AppleScriptFinderQuery` 用 `NSAppleScript`；抛 `FinderPermissionDenied` 表示未授权）；`@MainActor final class FinderSync: ObservableObject { @Published var currentPath:String?; @Published var available:Bool; init(query:FinderQuerying, recents:RecentsStore, now:@escaping ()->Date); func poll() async }`。`poll` 更新 `currentPath` 并把见到的目录以 `origin:.finder` upsert 进 `local` 源的 recents；遇 `FinderPermissionDenied` 置 `available=false` 并停止后续轮询，不重复抛。
- Consumes: Task 5 `RecentsStore`。

- [ ] **Step 1: 写失败测试**（注入假 `FinderQuerying`）：返回某路径 → `currentPath` 更新且 local 源多一条 finder-origin recents；路径变化 → `currentPath` 跟着变；抛 `FinderPermissionDenied` → `available=false` 且后续 `poll` 不再调用 query（断言 query 调用计数不再增长）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** `FinderSync` 与 `AppleScriptFinderQuery`。
- [ ] **Step 4: 跑测试确认通过**。
- [ ] **Step 5: Commit**。

---

### Task 12: 左栏 RecentsSidebar 视图

**Files:**
- Create: `Sources/FerryApp/Views/RecentsSidebar.swift`
- Delete: `Sources/FerryApp/Views/FavoritesSidebar.swift`

**Interfaces:**
- Consumes: `BrowserCoordinator`、`AppModel`（favorites 作为源）、`FinderSync.currentPath`、`RecentsStore` 条目（分组：每个源下「钉住」「⟳ Finder 当前」（仅 local）「Finder 最近」（仅 local，origin=.finder）「最近访问」（origin=.ferry）。
- Produces: 点源标题 → `coordinator.openInFocusedPane(source, nil)`；点目录条目 → `openInFocusedPane(source, path)`；右键条目（钉/取消钉、改显示名、从 recents 移除）、右键源（编辑连接、忘记 host、删除连接，沿用现有 `AppModel`/`forgetHost`）。

- [ ] **Step 1: 实现** `RecentsSidebar`，按上面的分组和交互；删除旧 `FavoritesSidebar`。
- [ ] **Step 2: 构建通过** `swift build`（视图层无单测，靠编译 + 后续手测）。
- [ ] **Step 3: Commit**。

---

### Task 13: PaneView + DualPaneView + 焦点高亮 + 文件操作 UI

**Files:**
- Create: `Sources/FerryApp/Views/PaneView.swift`、`Sources/FerryApp/Views/DualPaneView.swift`
- Delete: `Sources/FerryApp/Views/RemoteBrowserView.swift`

**Interfaces:**
- Consumes: `PaneViewModel`、`BrowserCoordinator`。
- Produces: 每栏一个带多选的文件表（`Set<String>` 选择）、面包屑、上一级按钮；双击按 `PaneViewModel.openEntry`；工具栏/右键：新建文件夹、重命名、删除；删除弹确认对话框，覆盖冲突弹「跳过/替换/两者都留」（接到 `TransferEngine` 的 `resolveConflict`，用 SwiftUI 的 confirmationDialog，因为 artifact 环境外的原生 app 可用原生弹窗）；`DualPaneView` 用 `HSplitView` 并排两栏，聚焦栏画高亮边框，点击栏切换 `coordinator.focused`。

- [ ] **Step 1: 实现** 两个视图与对话框接线。
- [ ] **Step 2: 构建通过** `swift build`。
- [ ] **Step 3: Commit**。

---

### Task 14: 拖拽——栏间 + 外部拖进 + 外部拖出（file promise）

**Files:**
- Modify: `Sources/FerryApp/Views/PaneView.swift`
- Create: `Sources/FerryApp/Views/RemoteFilePromise.swift`
- Test: `Tests/FerryAppTests/DragTests.swift`（可单测的部分）

**Interfaces:**
- Produces:
  - 拖进：`.onDrop(of:[.fileURL])` → `coordinator.transferDropped(externalURLs:to:move:false)`（进远程栏 = 上传）。
  - 栏间：栏内项可拖，投到另一栏 → `transferDropped(items:from:to:move:⌘按下?)`；默认拷贝，按 ⌘ 移动（用 `NSEvent.modifierFlags` 或 drop 的 operation 判定）。
  - 拖出：本地项给 `NSItemProvider(contentsOf: fileURL)`；远程项用 `NSFilePromiseProvider`，其 delegate 在落地时用 `TransferEngine` 把远程文件分块下载到承诺的目标 URL。
- Consumes: Task 10 `transferDropped`、Task 9 下载。

- [ ] **Step 1: 写失败测试**（能单测的逻辑）：`RemoteFilePromise` 的 delegate 在被要求写入时，把远程内容分块写到给定 URL，结果文件内容正确（用 loopback 源 + 临时目标 URL，不走真实拖拽）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** 三类拖拽接线与 `RemoteFilePromise`。
- [ ] **Step 4: 跑测试确认通过**，`swift build` 通过。
- [ ] **Step 5: Commit**。

---

### Task 15: App 组装 + 迁移 + Info.plist + 清理 + 打包

**Files:**
- Modify: `Sources/FerryApp/AppModel.swift`、`Sources/FerryApp/Views/RootView.swift`、`Sources/FerryApp/FerryMain.swift`
- Delete: `Sources/FerryApp/SessionViewModel.swift`（职责已拆到 ConnectionPool/PaneViewModel；保留其中仍被复用的 `SessionState`/`Connector`/错误描述则移到合适位置）
- Modify: `scripts/make-app.sh`（Info.plist 加 `NSAppleEventsUsageDescription`）
- Test: `Tests/FerryAppTests/MigrationTests.swift`

**Interfaces:**
- Consumes: 前面全部。
- Produces: `AppModel` 构建 `ConnectionPool`/`RecentsStore`/`TransferEngine`/`FinderSync`/`BrowserCoordinator`；启动时跑一次 `RecentsStore.migratePins(from:favorites)`；`RootView` 改为 `NavigationSplitView{ RecentsSidebar } detail:{ DualPaneView }`，默认画面左右两栏都是 `local` 落在 HOME；`make-app.sh` 的 Info.plist 增加 Apple Events 用途文案。

- [ ] **Step 1: 写失败测试**：带两个 bookmarks 的 favorites.json + 空 recents.json，启动迁移后 recents 有两条 pinned、source 指向对应 favorite；迁移幂等（再跑一次不重复加）。
- [ ] **Step 2: 跑测试确认失败**。
- [ ] **Step 3: 实现** 组装、迁移、Info.plist、删除死代码（旧 `SessionViewModel`/`RemoteBrowserView`/`FavoritesSidebar` 的引用清干净）。
- [ ] **Step 4: 跑全量测试 + 构建**：`swift test` 全绿，`swift build -c release --product Ferry` 通过。
- [ ] **Step 5: 跑 `scripts/make-app.sh`** 产出签名 app（图标沿用现有 `icon/Ferry.icns`）。
- [ ] **Step 6: Commit**。

---

## Self-Review

- Spec coverage：本地浏览(3)、双栏(10/13)、栏间搬文件(8/9/10/14)、外部拖进拖出(14)、左栏 recents 兼切换(5/12)、Finder 两路同步(5/11/12)、文件操作全集(3/4/8/13)、打开文件本地默认App远程预览(7)、分块流式(1/4/9)、每源一会话连接池(6)、软链(2/3/4)、合并与覆盖安全(8)、迁移(5/15)、单窗口与 Info.plist(15)——均有归属。
- Review Focus：跨源移动部分失败(8)、目录合并不删目标(8)、软链导航(2/3/4)、每源会话 host key 变更(6)、Finder 不挤占用户 recents(5)、大文件不 OOM 与取消清理(1/9) 均落到具体任务测试。
- 类型一致性：`FileSource`/`SourceRef`/`RecentEntry`/`RemoteEntry.resolvedIsDirectory`/`ConflictResolution`/`BrowserCoordinator` 接口在各任务 Interfaces 块一致；远程分块读写签名显式依赖 Task 1 结论定型，后续任务据此。
- 比例：计划以签名、测试名与断言为主，不含完整函数体；相对本期代码量属合适粒度。
- 一处前置风险已显式隔离：Task 1 spike 若证明 Citadel 不支持带 offset 分块读写，则回到设计调整流式方案（note 里已写退路），不至于在 Task 4 才发现。
