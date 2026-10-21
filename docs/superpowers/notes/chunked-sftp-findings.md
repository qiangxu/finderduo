# Citadel 分块 SFTP 读写结论

结论：Citadel 0.12.1 支持带 offset 的分块读写，不需要退路方案。验证见 `Tests/FerryKitTests/ChunkedSFTPSpikeTests.swift`，两个测试都对着 loopback 服务器通过。

## Citadel 实际暴露的 API

`SFTPClient.openFile(filePath:flags:)` 返回 `SFTPFile`，之后在句柄上做：

```swift
func read(from offset: UInt64 = 0, length: UInt32 = .max) async throws -> ByteBuffer
func write(_ data: ByteBuffer, at offset: UInt64 = 0) async throws
func readAttributes() async throws -> SFTPFileAttributes   // .size 可得总长度
func close() async throws
```

另有 `readAll()`（按 size 循环 read，内存一次装全）和 `sftp.withFile(filePath:flags:_:)`（自动 close 的闭包版）。

## 关键行为

- 句柄生命周期：open 一次，跨块持有，最后 close。每块重开没有必要，也更慢。`read` 和 `write` 在句柄已 close 后抛 `SFTPError.fileHandleInvalid`；重复 close 是安全的。
- 读：`read(from:length:)` 是 SFTP 的 offset 读。返回的字节数可能少于 `length`（服务器可短读），调用方必须按实际 `readableBytes` 推进 offset，不能假设读满。
- EOF：offset 在文件末尾或之后时，Citadel 把 SFTP EOF 状态转成空 `ByteBuffer`（`readableBytes == 0`），不抛错。循环读到空 buffer 即结束；若已知总长度，也可按 size 计数结束。
- 写：`write(_:at:)` 是 offset 写，内部按 32000 字节切片逐包发送，所以单次传多大都行，但建议每块 256 KiB 左右以控制内存和进度粒度。顺序写时 offset 由调用方累加。
- 创建与截断：由 open 的 flags 决定。覆盖写新文件用 `[.write, .create, .truncate]`（与现有 `SFTPSession.upload` 一致）。不带 `.truncate` 时保留已有内容，不带 `.create` 时文件不存在会失败。测试里对已有 200 字节的文件用 `.truncate` 写入后，内容恰好等于新写入的两段。
- 读用 `flags: .read`。

## Task 4 的 FileSource 流式接口应定型为

远程实现持有一个打开的 `SFTPFile`，接口按“句柄 + offset”设计：

```swift
// 读
func openRead(_ path: String) async throws -> ReadHandle          // 内部 openFile(.read)，并取 size
// ReadHandle.read(offset: UInt64, length: Int) async throws -> Data   // 空 Data 表示 EOF，可能短读
// ReadHandle.close() async throws

// 写
func openWrite(_ path: String) async throws -> WriteHandle        // 内部 openFile([.write, .create, .truncate])
// WriteHandle.write(_ data: Data, at offset: UInt64) async throws
// WriteHandle.close() async throws
```

要点：调用方用 `defer`/`do-catch` 保证出错也 close；复制循环按实际读到的字节数推进 offset；EOF 判定为返回空 Data。本地实现用 `FileHandle` 做同样形状的 seek 读写，两端对称。

## 注意事项

- 测试服务器 `TempDirSFTPDelegate` 的句柄按 offset seek，所以验证的是 Citadel 客户端的 offset 语义和协议往返；真实 OpenSSH 的短读行为仍靠“按实际字节数推进”来兜底，建议后续有条件时对真机再跑一次。
- 未验证并发多个 read 请求流水线（pipelining），Citadel 的 `sendRequest` 看起来可以并发，但本 spike 没测，需要吞吐优化时再做。
