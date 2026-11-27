# Mac → Windows USB 文件传输速率与切屏断流优化方案

本文档记录 **Mac → Windows** 方向 USB 文件传输（`0x10` → `0xA3` / `0x37` / `0xA7`）速率过慢及鼠标从 Windows 移回 Mac 时 Windows 传输框消失问题的根因分析、分阶段优化设计与验证方案。

---

## 1. 背景与实测基线

基于同一根 OTi USB 桥接线（`VID 0x0EA0` / `PID 0x2213`）与同一对 Mac / Windows 主机实测日志统计：

| 传输方向 | 实测样本 | 平均吞吐 | 协议帧特征 |
|---|---|---|---|
| **Windows → Mac** | ~108 MB（`108,142,915 B`） | **~18 MB/s**（~6 秒） | Windows 单帧 `0xA3` 携带 `8,381,312 B`（~8 MB）多块突发 |
| **Mac → Windows** | ~274 MB（`274,148,974`–`274,177,043 B`） | **~1.0 MB/s**（4 分 27~30 秒） | Mac 每个 `0xA3` 帧仅携带 `65,000 B`（~63.5 KB） |

### 1.1 SCSI 通道写时序特征

从底层 SCSI 日志观察到的单次 `sendBlocks([frame])` 时序：

1. `POLL tx=2`（`D8 00 03`，等待桥就绪）→ 首块 64 KB `D9 2A` 完成：耗时 **28–64 ms**（包含桥固件 / 对端事务握手延迟）；
2. 紧随其后的连续第 2 块 64 KB `D9 2A`（全零伴随块）完成：仅耗时 **3–4 ms**（等效链路连续写速率 **~16–21 MB/s**）。

也就是说，物理链路本身具备 ~16–21 MB/s 的连续写入能力，当前 ~1.0 MB/s 完全是小包事务开销导致的协议层瓶颈。

### 1.2 切鼠标断流对照记录（同体积 ~274 MB 文件 5 次实测）

- **传输中途未切回鼠标（2 次）**：均完整传完，耗时 4 分 27 秒与 4 分 30 秒。
- **传输中途将鼠标从 Windows 移回 Mac（3 次）**：均在跨屏 / 对端控制帧到达窗口发生写入失败并中止：
  - 错误签名一致：`write failed: code=2 status=2 sense=700009000000000a00000000850000000000`（SCSI `CHECK CONDITION`，Sense Key `0x09` = Aborted Command，ASC `0x85`）；
  - 中断后从积压 RX 中集中吐出 `Cmd_Notify_KM_Switch_To_Remote`、`Cmd_Post_Remote_Screen_Info`、以及 Windows 侧发来的 `0x11`（`ErrStr: "No error"`）与连续 `0x0f`（`ErrStr: "No such file or directory"`）帧；
  - Windows 端传输进度框随即消失，且 Mac 侧队列恢复后出现误触发 `Peer cursor left its edge` 回切。

---

## 2. 根因分析

### 2.1 速率慢（~1.0 MB/s）：65 KB 单块分片 + 50% 空伴随块 + 高频握手延迟

1. **分片上限被硬编码为 65,000 B**：
   - [`OTISession.sendFileStream`](../Sources/OTIFrame.swift#L691-L715) 中写死了 `let chunkSize = 65000`。
   - 274 MB 文件被切分成 **4,219 个独立的 `0xA3` 帧**；而协议本身支持单帧最大 `0x800000`（8 MB，见 [`FILE-TRANSFER-RE.md`](reverse-engineering/FILE-TRANSFER-RE.md#L247-L251)），且 [`OTIFrame.encodedBlocks()`](../Sources/OTIFrame.swift#L68-L85) 与 [`SCSITaskTransport.sendBlocks(_:)`](../Sources/SCSITaskTransport.swift#L253-L308) 已具备多块突发能力，但文件发送路径未能利用。
2. **每 65 KB 重复支付握手延迟与 1 倍全零伴随块**：
   - [`SCSITaskTransport.sendBlocks(_:)`](../Sources/SCSITaskTransport.swift#L279-L294) 对每一帧执行：`POLL tx=0`（排空 RX）→ `POLL tx=2`（等待 TX 就绪）→ 发送 64 KB 数据块 → **发送 64 KB 全零伴随块**。
   - 有效载荷率不足 **50%**（传 65,000 B 实际写 131,072 B USB 数据），且每一帧都要付出 ~40–60 ms 的事务启动耗时：
     $$\frac{65{,}000\text{ B}}{63\text{ ms}} \approx 1.03\text{ MB/s},\quad 4{,}219 \times 63\text{ ms} \approx 266\text{ s}$$
     与实测 267–270 秒高度一致。
3. **次要开销（C 层同步磁盘日志与内存分配）**：
   - [`SCSITaskShim.c`](../Sources/SCSITaskShim.c#L45-L70) 中 `oti_scsi_log()` 对每次 `D9 2A`（含全零伴随块）及 `POLL tx!=0` 都同步执行 `stat` → `fopen` → `fprintf` → `fclose` 写入 `/tmp/kmlink-scsi.log`（274 MB 产生 1.2 万+ 次文件开关并频繁触发 2 MB 日志轮转）；
   - [`oti_usb_send_raw_block64k`](../Sources/SCSITaskShim.c#L573-L584) 每发送一块 64 KB 都会 `malloc(65536)` + `memcpy` + `free`，Swift 侧也会为伴随块重复分配 `Data(count: OTIFrame.frameSize)`。

### 2.2 切鼠标导致传输框消失：同步阻塞 `usbQueue` 引发半双工碰撞与错误发 `0xA7`

四个环节构成了完整的故障链：

1. **`fulfillDownloadRequest` 在 `usbQueue` 上同步跑完整文件循环**：
   - [`USBLink.pump()`](../Sources/USBLink.swift#L780-L793) 收到 `0x10`（`DownloadMultipleFile`）后，直接同步调用 [`OTISession.fulfillDownloadRequest`](../Sources/OTIFrame.swift#L717-L747)。
   - `pump()` 运行在 [`LinkNode`](../Sources/LinkNode.swift#L41) 唯一的串行队列 `usbQueue` 上；整个文件传完前（数分钟内），`pump()` **完全不返回**，也无法消费收到的协议帧。
2. **KM 切屏命令在 `rxQueue` 中得不到应答，触发半双工桥 `sense 09/85`**：
   - 发送期间 `sendBlocks()` 每次写入前会调用 [`drainPendingRxLocked()`](../Sources/SCSITaskTransport.swift#L311-L322)，把 Windows 发来的 `Cmd_Notify_KM_Switch_To_Remote` 等控制帧读入内存队列 `rxQueue`，但因 `pump()` 被占死，**没人取出处理，也不会回复 `Cmd_Get_KM_Switch_Acknowlege`**。
   - 鼠标从 Windows 移回 Mac 时，Windows 等不到切换 ACK 会重发控制帧，而 Mac 侧每隔 ~60 ms 连续压入 `D9 2A` 写块；半双工 SCSI 桥在双向并发冲突或状态切换窗口直接拒绝写入，返回 **`CHECK CONDITION`（`status=2`, sense `0x09/0x85`）**。
   - 当前 [`SCSITaskTransport.sendBlocks(_:)`](../Sources/SCSITaskTransport.swift#L272-L306) 仅原地重试 `4 × 200 ms`（不足 1 秒），期间仍不让出给 `USBLink` 消化 `rxQueue`，重试耗尽后直接抛出异常。
3. **单块失败即丢弃整文件，且无条件补发 `0xA7`（正常结束帧）**：
   - [`OTISession.fulfillDownloadRequest`](../Sources/OTIFrame.swift#L728-L746) 中，`catch` 捕获单块写入失败后仅调用 `onError?`，随即退出该文件的流发送循环，并**仍然无条件执行最后的 `sendFrame(payloadType: 0xA7, ...)`**：
     ```swift
     do {
         try sendFileStream(...)
         try sendFrame(payloadType: 0x37, ...)
         onSent?(file.path, size)
     } catch {
         onError?("\(file.path): \(error)")
     }
     // 即使上面中途抛出异常，依然向 Windows 发送 DownloadFinish (0xA7)
     try sendFrame(payloadType: 0xA7, payload: OTIFileTransfer.encodeDownloadFinish(multiSessionID: request.multiSessionID))
     ```
   - Windows GO! Bridge 收到 `0xA7`（或探测到会话已结束）后立刻关闭传输进度对话框。
4. **连带副作用（鼠标回跳）**：
   - `pump()` 阻塞期间，`KMEngine` 仍停留在 `_controllingRemote == true`（主控态），把用户移回 Mac 后的本地指针事件继续截获并排队进入 `usbQueue`。
   - 传输一报错释放 `usbQueue`，排队中的 [`LinkNode.flushPendingMouseMoves()`](../Sources/LinkNode.swift#L476-L497) 先于切屏状态更新执行，误判 `peerCursorExited` 并反手向 Windows 发送 `Cmd_Force_Remote_To_Switch_Local`，造成控制权反复抖动。

---

## 3. 分阶段优化方案

遵循先稳后快原则：先解决切屏断流与状态机死锁（P0），再放大多块突发吞吐（P0/P1），最后收敛 C 层与可观测性开销（P2/P3）。

### 阶段一（P0）：非阻塞分片发送状态机 + 帧间 RX 协同调度

**目标**：无论传输多大文件，USB 通道每发送完一个分片（~100–160 ms 内）都立即让出调度权给 `pump()`，保证 KM 切屏帧、ACK 与对端取消命令随时响应；局部 `09/85` 冲突可消化 RX 后恢复续传，失败时不误发 `0xA7`。

#### 1.1 将 `fulfillDownloadRequest` 拆为状态机 `OutgoingTransferState`

在 `Sources/USBLink.swift` 中新增出站传输任务队列（`outgoingTransfers: [OutgoingTransfer]`），将原本阻塞循环的状态外置：

- **会话与文件游标**：`multiSessionID: UInt32`、`files: [OTIFileTransfer.DownloadFile]`、`fileIndex: Int`
- **当前文件状态**：
  - `phase`: `.sendDownloadAck` → `.openFile` → `.sendChunk` → `.sendFileAttr` → `.sendFinish`
  - `handle: FileHandle?`、`fileSize: UInt64`、`createdAt: Date`、`modifiedAt: Date`
  - `chunkSize: Int`、`totalChunks: UInt32`、`nextChunkIndex: UInt32`（1-based）
- **原位重传缓冲**：
  - `pendingChunk: (index: UInt32, data: Data)?`（当前正在发送的分片载荷，未成功前保留以便重传，避免重新 `seek`/读盘，也便于自适应降级分块大小）
  - `retryCount: Int`、`nextRetryAt: Date`

#### 1.2 `LinkNode` / `USBLink` 协同调度与防碰撞顺序

1. **`pump()` 收到 `0x10` 仅校验并入队**：
   - 解析 `DownloadRequest`，对路径做 `validatePath` 检查并入队 `outgoingTransfers`，**立即返回**，不再阻塞 `pump()`。
2. **有活跃出站任务时的驱动循环**：
   - 在 `LinkNode` 的 `usbQueue` 上使用连续调度（`scheduleOutgoingTransferStep()`，通过 `usbQueue.async` 链式步进，而非干等 50 ms 定时器周期；仅在遇到重试退避 `nextRetryAt > now` 时使用 `asyncAfter`）：
   - **每一步严格遵循"先收后发"顺序**：
     1. 若状态为 `.connected`，先执行 `usb.pump()` **把桥侧待读块和 `rxQueue` 全部消费干净**（包括处理 `Cmd_Notify_KM_Switch_To_Remote`、回复 `Cmd_Get_KM_Switch_Acknowlege`、切换 `KMEngine` 至 `usbSlaveActive`、处理 `0x11` / `0x0f` 终止帧）；
     2. 若仍有活跃 `OutgoingTransfer` 且 `Date() >= nextRetryAt` 且 `peerOnline`，调用 `usb.stepOutgoingTransfer()` **发送至多 1 帧**（`0xA1` Ack、1 个 `0xA3` 分片、`0x37` 属性或 `0xA7` Finish）；
     3. 如果还有剩余工作，投递下一个 `usbQueue.async` 步进任务，让其它短任务（如 HID 键鼠事件、主线程派发的切换指令）也有机会插入执行。
3. **防止鼠标回跳误触发**：
   - 在 `LinkNode.flushPendingMouseMoves()` 执行 `peerCursorExited` 检查前，或当 `usb.hasPendingRx()` / 刚消费到切屏入站指令时，确保先完成 `pump()` 状态同步；若 `KMEngine` 已退出主控态，丢弃过期 `onPeerCursorMaybeExited`。

#### 1.3 分片重传与失败语义修正

- **分片级退避重试**：
  - 当单个 `0xA3` 分片遇到桥忙 / `sense 09/85` / 写超时时，保留 `pendingChunk`（不推进 `nextChunkIndex`，不关闭文件）；
  - 每次失败先让出当前步进并立即跑一轮 `pump()` 消化掉对端刚发过来的 `Cmd_Notify_KM_Switch_To_Remote` 与回复 ACK，然后按退避时间（如 `120 ms`、`250 ms`、`500 ms`、`800 ms`、`1.2 s`、`1.5 s`，最多 6–8 次）重试发送；
  - 重传整帧时由 `OTISession.sendFrame` 分配**新的递增 `sequence`**（严禁复用旧 `sequence`，防止接收端 [`OTIBlockAssembler`](../Sources/SCSITaskTransport.swift#L7-L80) 或 Windows 侧将半截旧分片与新分片按 seq 混拼）。
- **严禁失败时发送 `0xA7`**：
  - 仅当所有合法文件均完整发完 `0xA3` + `0x37` 后，才进入 `.sendFinish` 发送 `0xA7`；
  - 当单个文件读取失败、对端返回 `0x0f`/`0x11` 报错或重试耗尽中止任务时，关闭 `FileHandle`、清理状态并上报错误日志，**绝不发送 `0xA7` 正常完成包**（若当前 `multiSessionID` 对端已取消，停止后续文件发送）。
- **解析 Windows 侧回发的 `0x11` 与 `0x0f` 错误/取消帧**：
  - 从实测抓包已知 Windows 侧会发回两种二进制控制帧（LE 字段 + `"ErrStr"` + u32LE 长度 + UTF-16LE 文本，布局与 [`parseErrorResponse`](../Sources/OTIFileTransfer.swift#L325-L345) 中的 `0xA9` 高度一致）：
    - `0x11`: `11 | u32LE multiSessionID | u32LE errorCode | "ErrStr" | u32LE msgBytes | UTF-16LE message`（Session 级结果/中止）
    - `0x0f`: `0f | u32LE fileID | u32LE errorCode | "ErrStr" | u32LE msgBytes | UTF-16LE message`（单文件级错误，如 `0x02` `"No such file or directory"`）
  - 在 `OTIFileTransfer` 与 `USBLink.pump()` 中补充解码并在匹配当前活跃 `multiSessionID` / `fileID` 时立即中止对应出站传输，避免继续向已取消的会话无效发包。

---

### 阶段二（P0/P1）：启用 `0xA3` 多块突发发送（Multi-Block Burst）

**目标**：把每帧携带的 `0xA3` 数据量从 65 KB 放大到兆字节级，将 40–60 ms 事务握手延迟与 64 KB 全零伴随块开销摊薄 15–30 倍，使 Mac → Windows 速率提升至 **10–16 MB/s**（274 MB 文件从 ~4.5 分钟缩短至 ~18–28 秒）。

#### 2.1 分块大小对齐与性能权衡

每个 64 KB SCSI 块的最大有效净荷为 `OTIFrame.maxBlockPayload = 0xFFEC - 0x14 = 65,496 B`，`0xA3` 自身头占 **17 字节**（`1B cmd + 4B sessionFileID + 4B totalCount + 4B currentCountIndex + 4B dataLength`）。

实测 Windows 端 `GO! Bridge` 发往 Mac 的 128 块分片实际使用 **`8,381,312 B = 128 × 65,479`**（即 `N × (65,496 - 17)`），令每块等效净荷按 `65,479 B` 缩放，同时使最后一个分片块留出 `17 B` 余量（刚好容纳 17B 头，绝不溢出到第 `N+1` 块）。因此单帧块数 $N > 1$ 时按下面公式对齐：
$$\text{chunkSize} = N \times (65{,}496 - 17) = N \times 65{,}479$$

| 分块方案 | 实际 `chunkSize` | 传输块结构（含 1 零伴随块） | 有效载荷率 | 实测/估算单帧占线时间（57ms 握手 + 3.56ms/块） | 估算吞吐 | 鼠标切屏最大等待延迟 |
|---|---|---|---|---|---|---|
| 现状（1 块） | `65,000 B` | 1 数据 + 1 零块 | 49.6% | ~64 ms | ~1.0 MB/s | ~64 ms |
| 16 块（~1 MB） | `1,047,664 B` | 16 数据 + 1 零块 | 94.1% | ~115 ms | ~8.7 MiB/s | ~115 ms |
| 32 块（~2 MB，实测基线） | `2,095,328 B` | 32 数据 + 1 零块 | 97.0% | **171 ms（实测）** | **11.6 MiB/s（实测）** | ~171 ms |
| 64 块（~4 MB） | `4,190,656 B` | 64 数据 + 1 零块 | 98.5% | ~285 ms | ~14.0 MiB/s | ~285 ms |
| **128 块（~8 MB，当前默认 / 对齐 Win）** | **`8,381,312 B`** | **128 数据 + 1 零块** | **99.2%** | **~513 ms** | **~15.8–16.3 MiB/s** | ~513 ms |

- **32 块真机基线诊断与默认切至 128 块（`8,381,312 B`，对齐 Windows `GO! Bridge`）**：
  - 对 `32` 块（~261.5 MiB 文件、131 帧）的真实 SCSI 日志分析显示：传输稳定跑在 **11.6 MiB/s**（`p50` 帧间间隔 **171 ms**，期间 `sense 09/85` 为 0 次、切屏不丢框）；
  - 进一步分解 SCSI CDB 耗时发现：USB 2.0 高速链路本身写入 64 KB 块仅 **~3.5–4.0 ms/块**（约 **~18.1 MiB/s**），而每帧开头的 `POLL tx=N → 首块 D9 2A` 有几乎恒定的 **~57 ms**（主要来自 Windows 对端轮询休眠周期），这是阻碍 `32` 块突破 `12 MiB/s` 的主导原因；
  - 将默认突发提升至与 Windows 同等的 **128 块（`8,381,312 B`）**，并消除多余 `POLL tx=0`、中间 chunk 同步磁盘日志与多层 8 MB 拷贝后，57 ms 握手开销从占总时间 33% 降至 ~11%，理论吞吐逼近 **~15.8–16.3 MiB/s**（可通过 `KMLINK_TX_BLOCKS=32` 或 `64` 按需回调）；
  - 鼠标从 Windows 移回 Mac 时，`stepOutgoingTransfer()` 每次最多只推进 1 帧并在 ~0.5 s 内让出 `usbQueue` 完成 `Cmd_Get_KM_Switch_Acknowlege`，兼顾高速传输与断流保护。
- **自适应块数平滑降级（Adaptive Burst Fallback）**：
  - 若当前突发块数 $N > 1$ 在首分片重试（第 2/4/6 次）发生连续写入失败，按 **`128 → 64 → 32 → 16 → 4 → 1`** 平滑降级并重新对齐分片计数，优先保证传输不断线。

#### 2.2 协议与固件兼容性核验（真机实测发现与修复）

真机验证（32 块突发，~261.5 MiB 大文件实测稳定 **11.6 MiB/s** 且切屏不消失、数据完整落地）确认了多块协议兼容性，并揭示出以下协议与时序要点：

1. **`OTIFrame.encodedBlock` 中 `w[0]` 字段必须按 64 KB 块单调递增（关键发现）**：
   - 初版实现将多块发送的 `w[0]` 硬编码为 `1`（`w[0] = totalFragments > 1 ? 1 : sequence`），`w[1] = sequence`。真机下虽然 32 块 SCSI 写入全部返回 `rc=0`，但 Windows `OTiTransfer` 将所有多块 `0xA3` 静默丢弃（仅接收了单块的 `0xA1`、`0x37`、`0xA7`），导致无实际文件数据落地。
   - 核对 Windows 发往 Mac 的多块 `0xA3` RX 包头确认：Windows 端 `w[0]` 是**每个 64 KB 块递增 1 的全局块序号**（例如 73 块 `0xA3` 起始 `w[0]=0x07B9`，下一条 `0x37` 变为 `0x07B9 + 73 + 1 = 0x0803`），而 `w[1]` 才是每帧的消息序号。
   - 修复：[`OTISession`](../Sources/OTIFrame.swift) 维护 `nextBlockSequence`，按 `baseBlockSeq &+ UInt32(index)` 填写每个 64 KB 块的 `w[0]`（单块加 1，$N$ 块加 $N$，零伴随块不计数），使多块 `0xA3` 被对端正确重组接收。
2. **去除发送前冗余 `POLL tx=0` 与定时器双重轮询**：
   - [`SCSITaskTransport.waitForTxReadyLocked`](../Sources/SCSITaskTransport.swift) 本身就会在等待 TX 就绪循环内自动接收并排空 `0x05` RX 块，因此发送前额外的 `drainPendingRxLocked()` 属于冗余 `POLL tx=0`；
   - 在 [`LinkNode`](../Sources/LinkNode.swift) 中通过 `outgoingImmediatePending` 标记在连续出站步进期间跳过 50 ms 定时器的重复空闲 `pump()`（退避等待窗口仍保持定时器正常拉取 RX）。
3. **`D8 00 03` 中 `txBlocks` 与桥固件 `0x06` / `0x07` 流控**：
   - `sendBlocks` / `sendContiguousBlocks` 发送 `totalTx = UInt8(min(255, blockCount + 1))`；当 $N \le 128$ 时 `blockCount + 1 <= 129 <= 255`，未超出 `UInt8` 上限。
   - `SCSITaskShim.c` 默认保留 `POLL` 非 `0x07`（含 `0x06` 流控）以及首/末 `0xA3` chunk 第 0 块包头日志（过滤中间 chunk 与后续分片），既便于观测异常流控、又避免传输期间同步写盘。
4. **保留端序不变量**：
   - 严格遵守 `AGENTS.md` 不变量：Mac → Windows 方向 `0xA3` 内层头（`sessionFileID`、`totalCount`、`currentCountIndex`、`dataLength`）继续使用 **big-endian**（[`OTIFileTransfer.encodeFileData`](../Sources/OTIFileTransfer.swift) / [`OTISession.sendFileDataChunk`](../Sources/OTIFrame.swift)）。

---

### 阶段三（P2）：零拷贝数据面与 C/Swift 内存开销收敛

1. **抑制高频数据块同步磁盘日志（[`Sources/SCSITaskShim.c`](../Sources/SCSITaskShim.c)）**：
   - 默认对 `rc == 0` 的 `0xA3` 后续分片（`fragIdx > 0`）、中间 chunk（保留首/末 chunk 第 0 块包头）、`type=0x00` 零伴随块以及常规 `POLL 0x07` 跳过 `/tmp/kmlink-scsi.log` 同步磁盘写入；提供 `KMLINK_SCSI_VERBOSE=1` 开启全量日志。
2. **全链路零拷贝 TX 与 RX 优化**：
   - **C 层（`SCSITaskShim.c`）**：去除 `oti_usb_send_raw_block64k` 内的 64 KB `memcpy` 与 `tx_buf64k` 中转（同步写直接传入调用方只读缓冲区），同时去除 `oti_usb_read_block64k` 读前不必要的 64 KB `memset`；
   - **TX 编码与传输（[`OTIFrame.swift`](../Sources/OTIFrame.swift) + [`SCSITaskTransport.swift`](../Sources/SCSITaskTransport.swift)）**：新增 `OTISession.sendFileDataChunk` 与 `OTIMultiBlockTransport.sendContiguousBlocks`，复用连续 64 KB 对齐暂存缓冲 `txStagingBuffer` 直接组帧并按块指针零拷贝提交 `D9 2A`，任务空闲或断开时调用 `releaseStagingBuffer()` 释放；继续复用静态 `zeroBlock64K` 发送全零伴随块；
   - **RX 重组与解析（[`SCSITaskTransport.swift`](../Sources/SCSITaskTransport.swift) + [`OTIFrame.swift`](../Sources/OTIFrame.swift) + [`OTIFileTransfer.swift`](../Sources/OTIFileTransfer.swift)）**：复用 `rxScratchBlock` 读取 64 KB RX 块；`OTIBlockAssembler.feed` 单次预分配完成重组；`OTIFrame.decode` 与 `OTIFileTransfer.parseFileData` 改为直接解析头部并以 `Data` 切片返回载荷，消除 Windows → Mac 每 8 MB 块上的多次全量数组复制。

---

### 阶段四（P2/P3）：传输进度可观测性

- 在 `USBLink` / `LinkNode` / `AppModel` 增加节流后的发送进度回调（例如每 0.5–1.0 秒或每完成 10% 上报一次 `onFileProgress(name, sentBytes, totalBytes, speedMBps)`），并显示重试恢复信息；
- 解决大文件传输期间 UI 活动日志长时间只停留在 `"Copied 1 file(s) to USB clipboard"` 的黑盒体验，同时避免频繁刷新主线程 UI。

---

## 4. 涉及文件与改动清单

| 文件 | 改动职责 | 优先级 |
|---|---|---|
| [`Sources/OTIFrame.swift`](../Sources/OTIFrame.swift) | `OTISession` 维护按 64 KB 块单调递增的 `w[0]`（`nextBlockSequence`）；新增零拷贝 `sendFileDataChunk` 与 `releaseStagingBuffer()`；`OTIMultiBlockTransport` 新增 `sendContiguousBlocks`；`OTIFrame.decode` 改为头解析 + 切片提取 | P0 |
| [`Sources/OTIFileTransfer.swift`](../Sources/OTIFileTransfer.swift) | 默认设为 `defaultOutgoingBlocksPerFrame = 128`（`8,381,312 B`）；导出 `alignedFileChunkSize(blocksPerFrame:)`；`parseFileData` 改为仅拷贝 17B 头 + `Data` 切片；补充 `0x11` / `0x0f` 解码 | P0 |
| [`Sources/USBLink.swift`](../Sources/USBLink.swift) | 实现非阻塞 `OutgoingTransfer` 状态机、`stepOutgoingTransfer()` 调用 `sendFileDataChunk`、平滑降级 `128 -> 64 -> 32 -> 16 -> 4 -> 1`、`0x11`/`0x0f` 终止处理、空闲释放 staging buffer 及进度回调 | P0 |
| [`Sources/LinkNode.swift`](../Sources/LinkNode.swift) | 在 `usbQueue` 上实现与 `pump()` 交替步进调度、`outgoingImmediatePending` 去重定时器轮询；防止待消费 RX 切屏期间 `flushPendingMouseMoves()` 抢先误判回切 | P0 |
| [`Sources/SCSITaskTransport.swift`](../Sources/SCSITaskTransport.swift) | 实现零拷贝 `sendContiguousBlocks`，移除 `waitForTxReadyLocked` 前冗余 `drainPendingRxLocked()`；复用 `rxScratchBlock` 与单次预分配 `OTIBlockAssembler`；复用静态 64 KB 零块 | P0/P1 |
| [`Sources/SCSITaskShim.c`](../Sources/SCSITaskShim.c) | 去除 TX `memcpy`/`tx_buf64k` 与 RX 读前 `memset`；过滤 `rc == 0` 的 `0xA3` 中间 chunk/后续分片/`type=0x00`/`POLL 0x07` 同步写盘日志（保留 `POLL 0x06`、首/末 `0xA3` chunk 包头、`KMLINK_SCSI_VERBOSE=1` 与错误日志） | P2 |
| [`Sources/UI.swift`](../Sources/UI.swift) | 接入节流后的发送进度日志/状态更新 | P2/P3 |
| [`Sources/main.swift`](../Sources/main.swift) | 在 `--selftest` 中补充 `sendFileDataChunk` 逐字节对齐与复用清零尾校验、`128 -> 64` 降级、非零 `startIndex` 切片解码，以及多块 `0xA3`、非阻塞切屏与 `0x11`/`0x0f` 自测 | P0 |

---

## 5. 验证计划

### 5.1 离线单元测试（`--selftest` + `./verify.sh`）

在 [`Sources/main.swift`](../Sources/main.swift) 的 `--selftest` 套件中新增并跑通以下测试，每次代码改动后执行 `./verify.sh`（覆盖编译、`codesign` 严格校验、`--selftest`、UI 渲染与脚本 lint）：

1. **多块 `0xA3` 帧端到端回环**：分别用 `1 MB`（16 块）、`2 MB`（32 块）、`~8 MB`（128 块）构造包含 `0x00` 跨分片边界的 `0xA3` 载荷 → `encodedBlocks()` → `OTIBlockAssembler.feed()` → `OTIFrame.decode()` → `OTIFileTransfer.parseFileData()`，校验逐字节一致。
2. **传输期间非阻塞响应 KM 切屏**：在模拟传输一个多块文件过程中，向 `MockOTITransport.incoming` 注入 `Cmd_Notify_KM_Switch_To_Remote`；验证未等文件发完即可在下一帧前消费该命令并立刻发出 `Cmd_Get_KM_Switch_Acknowlege`，且文件所有分片最终完整送达。
3. **单分片临时写失败（`sense 09/85`）自动恢复**：让 `MockOTITransport` 在第 2 个分片前两次 `send` 失败（含多块场景），验证状态机使用新递增 `sequence` 重发同一 `currentCountIndex`、未漏传或重复写入数据，并正确发送 `0x37` 与 `0xA7`。
4. **重试耗尽禁止发送 `0xA7`**：持续注入 `writeFailed`，验证重试耗尽后中止传输、释放文件句柄，且发送帧列表中**不存在 `0xA7`**。
5. **对端中止帧（`0x11` / `0x0f`）响应**：解析真实抓包字节构造的 `0x11` 与 `0x0f` 帧，验证命中活跃会话后立即停止后续分片传输。

### 5.2 真机压测矩阵

在真实双机 USB 桥接环境下验证（需按 `AGENTS.md` 规范，使用最新安装构建并观察 `/tmp/kmlink-runtime.log` 与 Windows 接收文件校验和）：

1. **分块规模梯度测试（稳定性 + 吞吐）**：
   - 使用 100–300 MB 二进制文件依次实测 `65 KB (1 块)`、`1 MB (16 块)`、`2 MB (32 块)`、`4 MB (64 块)`、`~8 MB (128 块)`；
   - 记录总耗时、平均吞吐（MB/s）、`sense 09/85` 触发次数、Windows 侧 SHA-256 校验结果。
2. **传输中频繁跨屏切鼠标压测**：
   - 复制 200+ MB 文件到 Windows 后，在传输进度条行进期间连续执行 5–10 次 **Windows ↔ Mac 鼠标边缘来回跨屏** 与剪贴板文本同步；
   - 通过标准：Windows 传输进度框全程不消失、切屏响应无明显卡顿、无鼠标反弹回跳、文件完整落地且 SHA-256 与源文件一致。
3. **异常中断边界测试**：
   - 传输中途在 Windows 传输框点击 **取消**，验证 Mac 侧能及时停止发送并释放 `FileHandle`；
   - 传输中途退出 Windows 端 `GO! Bridge`，验证 Mac 侧立即识别离线并安全清理会话。

---

## 6. 架构不变量与风险控制

- **不变量坚守**（参见 [`AGENTS.md`](../AGENTS.md)）：
  - 保留 [`SCSITaskShim.c`](../Sources/SCSITaskShim.c) 通过 `dlopen` 加载 `SCSITaskLib.plugin` + `Probe`/`Start`（`IOServiceOpen` type `12`）的传输路径，不回退到被拒绝的 IOKit/DriverKit 接口；
  - 保持 `KMEngine` 独立 `CGEventTap` 线程与 `ClipboardSync` 独立串行队列隔离，不把文件或 USB 阻塞逻辑引入主线程或事件捕获回调；
  - 保持 `0xA3` 端序不对称（Mac → Windows TX 大端，Windows → Mac RX 小端）与 `0x39` `innerLen` 偏移规则。
- **回退策略**：
  - 将多块每帧最大块数封装为集中配置常量（支持后续通过设置或环境变量调节），如遇特定批次 OTi 固件不兼容大块突发，可即时降级回退至小块数（如 `16`、`4` 或 `1`），而阶段一的非阻塞状态机与禁发错误 `0xA7` 修复可独立生效、无硬件兼容性风险。
