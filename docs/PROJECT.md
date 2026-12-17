# zigtdx 项目详解

## 1. 背景与目标

`zigtdx` 是一个**协议层复刻项目**。上游 [electkismet/eltdx](https://github.com/electkismet/eltdx) 是一个用 Rust + Python 实现的通达信 7709 行情协议 SDK，其协议核心位于 `crates/eltdx-protocol`。本项目把该协议核心用 **Zig 0.17+** 重新实现，目标是：

1. **纯 Zig 可用**：Zig 程序无需 Python 解释器、无需 Rust 工具链、无需链接上游的原生扩展，直接 `@import("zigtdx")` 即可调用 7709 协议的全部 API。
2. **行为一致**：请求字节、响应解析结果与上游 Rust 实现逐字节一致；单元测试直接使用上游 crate 中冻结的二进制向量（frozen wire vectors）。
3. **内存与边界安全**：沿用上游的硬上限设计（解压输出、帧长、重同步字节数、代码数量等），避免畸形响应造成过量内存分配。
4. **层次清晰**：从底层编解码原语，到帧层、命令层、高层门面、TCP 客户端，逐层可独立使用。

项目不包含：UI、回测、策略、HTTP/MCP 网关等上层业务（这些属于上游 SDK 的应用层，不在本协议复刻范围内）。

---

## 2. 目录结构

```
zigtdx/
├── build.zig               # 模块 / 静态库 / CLI / 测试 的构建定义
├── build.zig.zon           # Zig 包清单（name/version/zig>=0.17）
├── README.md               # 快速入门
├── LICENSE                 # 非商业学习与研究许可（见 LICENSE）
├── docs/
│   └── PROJECT.md          # 本文档
└── src/
    ├── zigtdx.zig           # 库入口：公共 API 门面、测试聚合
    ├── client.zig          # TCP 客户端（std.Io）
    ├── context.zig         # 高层解析门面（带错误细节）
    ├── cli.zig             # 示例命令行工具
    └── protocol/
        ├── error.zig       # 错误类型
        ├── unit.zig        # 基础类型 + 二进制原语 + GBK 解码
        ├── frame.zig       # 请求/响应帧、zlib、增量解码器
        ├── gbk_table.bin   # GBK→Unicode 紧凑码表
        └── cmd/            # 命令实现（与上游 commands/ 一一对应）
            ├── mod.zig
            ├── registry.zig
            ├── session.zig
            ├── security.zig
            ├── klines.zig
            ├── minutes.zig
            ├── trades.zig
            ├── auctions.zig
            ├── quotes.zig
            ├── resources.zig
            ├── limits.zig
            ├── money_flow.zig
            └── corporate.zig
```

代码量约 5300 行（含注释与测试），无第三方依赖。

---

## 3. 与上游 Rust 代码的对应关系

| 上游 Rust 文件 | Zig 文件 | 说明 |
| --- | --- | --- |
| `crates/eltdx-protocol/src/unit.rs` | `protocol/unit.zig` | Market / NormalizedCode / DateParts / KlinePeriod / AdjustMode、varint、差分价格、GBK 解码、紧凑浮点、分钟索引、K线时间解码 |
| `.../frame.rs` | `protocol/frame.zig` | RequestFrame / ResponseHeader / ResponseFrame / ResponseFrameDecoder / zlib 有上限解压 |
| `.../error.rs` + `limits.rs` | `protocol/error.zig` + 各模块常量 | 错误类型与各类上限 |
| `.../request.rs` | `cmd/registry.zig` + 各 `cmd/*.zig` | 命令号、请求构造（Rust 用 enum CommandRequest，Zig 用各模块独立函数） |
| `.../response.rs` | `context.zig` + 各 `cmd/*.zig` | Rust 的 enum CommandResponse 分发在 Zig 中由用户/Context 按命令显式选择解析函数 |
| `.../commands/session.rs` | `cmd/session.zig` | 心跳、握手 |
| `.../commands/security.rs` | `cmd/security.zig` | 代码表、代码数量、证券分类/板块推断 |
| `.../commands/klines.rs` + `delisted_bars.rs` | `cmd/klines.zig` | 周期K线与退市K线 |
| `.../commands/minutes.rs` | `cmd/minutes.zig` | 当日/历史/近期分时、分时副图、小走势图 |
| `.../commands/trades.rs` | `cmd/trades.zig` | 当日/历史成交明细 |
| `.../commands/auctions.rs` | `cmd/auctions.zig` | 集合竞价明细 |
| `.../commands/quotes.rs` | `cmd/quotes.zig` | 快照、旧版行情、增量刷新五档、分类行情 |
| `.../commands/resources.rs` + `limits.rs` | `cmd/resources.zig` + `cmd/limits.zig` | 服务器文件读取、板块元数据、涨跌停限制 |
| `.../commands/money_flow.rs` | `cmd/money_flow.zig` | 资金流向日数据 |
| `.../commands/corporate.rs` | `cmd/corporate.zig` | 股本变迁、财务批量、公司信息目录/内容 |

上游的 `crates/eltdx-runtime`（actor 引擎、槽位、重连、心跳调度）与 Python 层不在复刻范围内；本项目用 `client.zig` 提供一个同步、精简的 TCP 实现。

---

## 4. 7709 线协议要点

### 4.1 请求帧（12 字节头 + 负载）

```
偏移  长度  字段
0     1     前缀 0x0C
1     4     msg_id（小端 u32）
5     1     control（默认 0x01）
6     2     length（小端 u16）= 负载长度 + 2
8     2     length（重复一次，解码时必须相等）
10    2     msg_type（小端 u16，命令号）
12    N     负载
```

`RequestFrame.encode` 会把负载长度 +2 写入两个 length 字段；`RequestFrame.decode` 校验前缀、两个 length 一致、帧长精确匹配。负载上限 `65535 - 2 = 65533` 字节。

### 4.2 响应帧（16 字节头 + 压缩负载）

```
偏移  长度  字段
0     4     前缀 B1 CB 74 00
4     1     control
5     4     msg_id
9     1     reserved
10    2     msg_type
12    2     zip_length（压缩体长度）
14    2     length（解压后长度）
16    N     压缩体（zip_length == length 时未压缩）
```

解压规则：当 `zip_length != length` 时，负载是 zlib 流。Zig 0.17 使用 `std.compress.flate.Decompress`（`.zlib` 容器），输出用 `std.Io.Writer.Allocating` 收集，并限制到 `length + 1` 字节；输出长度必须精确等于声明的 `length`，zlib 流必须完整结束且无尾随数据。

`ResponseFrameDecoder` 支持**逐字节喂入**：内部缓冲按前缀 `B1 CB 74 00` 搜索帧起点，丢弃前缀前的噪声字节（重同步），保留部分前缀；对帧长、解压长度、重同步总量设置硬上限。

### 4.3 私有编码原语

- **varint（consumeVarint）**：首字节低 6 位为数值位，bit6 为负号标志，bit7 为继续位；后续字节低 7 位依次拼接到 `6 + 7*(n-1)` 位。最多 10 字节。
- **差分价格（consumePrice / decodeK）**：价格以“毫元”整数存储。快照/K线记录先写现价增量，再依次写昨收/开盘/最高/最低相对现价的增量，解析时逐项累加并 ×10。
- **紧凑浮点（getVolume）**：成交量/额用一种类 IEEE 的 4 字节压缩格式，按 `signed >> 24` 取指数量级、其余字节做尾数插值还原为 f64。
- **GBK 文本**：证券名称、服务器名、公司信息目录等字段为 GBK 编码的固定宽度字段，以第一个 NUL 之前的字节为准。项目内嵌一张 47,880 字节的紧凑码表（lead 0x81–0xFE × trail 0x40–0xFE，表项为 u16 LE Unicode 码点，0 表示未映射），解码时输出 UTF-8。

### 4.4 命令概览（26 个）

| 命令 | 名称 | 命令 | 名称 |
| --- | --- | --- | --- |
| 0x0004 | 心跳 | 0x000D | 握手 |
| 0x000F | 股本变迁 | 0x0010 | 财务批量 |
| 0x02C5 | 板块文件元数据 | 0x02CF | 公司信息目录 |
| 0x02D0 | 公司信息内容 | 0x044D | 代码表分页 |
| 0x044E | 代码数量 | 0x0452 | 特殊涨跌停限制 |
| 0x051B | 分时副图 | 0x052B | 退市K线 |
| 0x052D | K线/周期线 | 0x0537 | 当日分时 |
| 0x053E | 旧版批量行情 | 0x0547 | 增量刷新/五档推送 |
| 0x054B | 分类行情 | 0x054C | 批量快照 |
| 0x056A | 集合竞价明细 | 0x06B9 | 服务器文件读取 |
| 0x0FB4 | 历史分时 | 0x0FC5 | 当日成交明细 |
| 0x0FC6 | 历史成交明细 | 0x0FD1 | 小走势图 |
| 0x0FEB | 近期分时 | 0x0FFC | 资金流向日数据 |

注意三个行情命令**不可互换解析器**：0x054C 是显式代码列表的基础快照（一档买卖）；0x0547 是带游标的增量刷新（首次建立五档基线，数据体整体 XOR 0x93，靠代码标记切分变长记录）；0x053E 是旧版完整五档快照，其尾部字段需依据下一条记录的代码标记来推断长度。

---

## 5. 代码分层与调用方式

### 第 1 层：原语（`unit.zig` / `frame.zig`）

直接处理字节。适合已有自己传输层、只想复用协议编解码的用户。

```zig
var frame = try tdx.frame.decodeResponse(a, raw, tdx.frame.MAX_RESPONSE_PAYLOAD_SIZE);
defer frame.deinit(a);
const count = try tdx.security.parseCount(frame.data);
```

### 第 2 层：命令模块（`cmd/*.zig`）

每个命令提供 `xxxFrame(...)` 构造请求和 `parseXxx(...)` 解析响应，类型明确、字段与 Rust 版对应。请求构造函数统一返回**堆分配**的 `RequestFrame`（`data` 已在堆上），用 `deinit` 释放——这样返回栈数组切片导致悬垂指针的问题被彻底避免。

### 第 3 层：高层门面（`context.zig`）

`Context` 把 26 个命令的解析函数集中起来，解析失败时直接返回 Zig 错误值（可用 `protocol/error.zig` 的 `message` 获取说明），并提供配对的 `freeXxx` 方法（如 `freeCompanyContent`），适合希望快速接入的用户。

### 第 4 层：TCP 客户端（`client.zig`）

`Client` 基于 Zig 0.17 的 `std.Io` 接口（调用方提供 `std.Io.Threaded.io()` 或任意 Io 实现）：

- `init` / `connect`（便捷构造：连接 + 可选握手）/ `open` / `close`
- `request(msg_type, data)`：发帧并按 `msg_id` 匹配响应，未匹配的帧（推送）进入 `push_queue`，可用 `pollPush()` 取出
- `handshake()` / `heartbeat()`
- 业务快捷方法：`getSecurityCount` / `getSecurityList` / `getKlines` / `getSnapshots` / `getLegacyQuotes` / `getRefresh` / `getCategoryQuotes` / `getTodayMinutes` / `getHistoricalMinutes` / `getRecentMinutes` / `getMinuteAux` / `getSparkline` / `getTodayTicks` / `getHistoricalTicks` / `getAuctionSeries` / `getSpecialLimits` / `getMoneyFlow`

---

## 6. 内存管理约定

| 类型 | 释放方式 |
| --- | --- |
| `RequestFrame`（由 `xxxFrame` 构造） | `frame.deinit(allocator)` |
| `ResponseFrame`（`decodeResponse` / `Client.request` 返回） | `frame.deinit(allocator)`（内部 data/raw 均释放） |
| `[]Snapshot` / `[]LegacyQuote` / `[]SecurityCode` 等扁平数组 | `allocator.free(slice)`（或 Context 的 `freeXxx`） |
| `KlineSeries` / `MinuteSeries` / `TradePage` / `AuctionSeries` / `RefreshPage` / `LimitPage` / `MoneyFlowBatch` / `CapitalBatch` / `FinanceBatch` 等 | 各自的 `deinit(allocator)`，会递归释放内部 `record_hex` 等字段 |
| `HandshakeAck` / `HeartbeatAck` / `BlockMeta` / `CompanyInfoCategory` / 公司信息内容 | `Context` 的 `freeXxx`（含 `freeCompanyContent`）或手动释放内部字符串 |
| `Client` | `deinit()` 释放连接、解码器、推送队列、握手信息 |

所有解析函数在失败路径上都使用 `errdefer` 回滚已分配的资源。

---

## 7. 测试策略

- **冻结向量**：请求帧字节、响应解析结果直接采用上游 Rust crate 单元测试里的固定字节数组，保证跨语言行为一致。
- **覆盖层**：帧头编解码、zlib、逐字节增量解码/重同步、varint 往返、紧凑浮点、行情请求布局、K线、竞价、证券分类、文件请求布局等，共 57 个测试（`zig build test`），包含越界输入与分配失败回滚（`checkAllAllocationFailures`）回归测试。
- **真实主站冒烟**：`zigtdx-cli quotes` / `zigtdx-cli kline` / `zigtdx-cli smoke` 已对公网主站实测通过（握手、快照五档、日K与60分钟K线、代码表、当日分时、分类行情、五档刷新）。部分命令（当日成交、竞价明细、旧版行情、五档刷新）在主站上返回空或特殊数据，已用上游 Rust 解析器交叉验证：**本项目输出与上游逐值一致**。
- **边界防护测试**：解压输出超限、截断流、帧长不匹配等错误路径由帧层实现保证（对应 Rust 测试语义）。

---

## 8. 已知限制与后续方向

1. 客户端目前是同步阻塞模型，推送队列需要调用方在每次 `request` 后主动 `pollPush()` 消费；尚未实现自动心跳调度和断线重连（上游 runtime crate 有，但不在本协议复刻范围）。
2. `corporate` 模块目前提供帧构造和响应解析，尚未加入 `Client` 的快捷方法；可通过 `client.request()` + `cmd.parse*()` 组合使用。`money_flow`/`limits` 等已加入快捷方法。
3. GBK 码表仅覆盖双字节映射区；单字节区按 ASCII 直出，个别特殊字符（如 GBK 中的Euro符号）按未映射跳过。
4. 上游 `history_fund_flow`（0x052D category 22）经实测主站返回空，本项目未单独实现该废弃通道；`period="flow"` 仍可构造请求，但按普通K线解析会报错，符合上游“已废弃”的定位。
5. 分类行情（0x054B）等部分解析结构字段较多，目前暴露的是业务常用字段，保留了原始 56 字节尾部以备用。

---

## 9. 构建与验证命令

```bash
cd zigtdx
zig build                  # 生成 zig-out/lib/libzigtdx.a 与 zig-out/bin/zigtdx-cli
zig build test             # 运行 57 个单元测试
zig fmt --check src build.zig

# 帧工具
./zig-out/bin/zigtdx-cli encode 0x000d 01
./zig-out/bin/zigtdx-cli frame b1cb740000010000000004000d000500789ccb48cdc9c90700062c0215

# 实盘冒烟
./zig-out/bin/zigtdx-cli quotes 116.205.183.150:7709 sz000001 sh600000
./zig-out/bin/zigtdx-cli kline 116.205.183.150:7709 sz000001 day 5
./zig-out/bin/zigtdx-cli smoke 116.205.183.150:7709   # 多命令冒烟
```
