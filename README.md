# zigtdx

用 Zig (0.17+) 实现的 **7709 通达信行情协议** 纯 Zig 库，协议行为对齐 [electkismet/eltdx](https://github.com/electkismet/eltdx) 的 Rust 协议核心。

- 零第三方依赖，仅使用 Zig 标准库
- 覆盖 26 个协议命令：帧编解码、zlib 解压、增量解帧、GBK 解码、K线、分时、成交明细、集合竞价、行情快照、资金流、财务与公司信息等
- 内置基于 `std.Io` 的同步 TCP 客户端（握手、心跳、请求/响应配对、推送帧队列）
- 对所有解析入口做边界检查与硬上限防护，失败路径通过 `errdefer` 完整回滚
- 57 个单元测试，包含上游冻结二进制向量与分配失败回归测试

> 本项目仅用于协议学习与数据接口研究，非官方项目，不构成任何投资建议。请阅读 [License](#license) 与免责声明。

## 环境要求

- **Zig 0.17.0+**（使用 `std.Io` 新接口）
- 可选：可访问通达信 7709 行情服务器（仅 TCP 客户端与 CLI 实盘示例需要）

## 目录结构

```text
build.zig / build.zig.zon       Zig 包定义（模块、静态库、CLI、测试）
src/
  zigtdx.zig                    库入口 / 公共 API 门面
  client.zig                    同步 TCP 客户端
  context.zig                   高层解析门面
  cli.zig                       命令行示例与冒烟工具
  protocol/
    error.zig                   协议错误集合
    unit.zig                    基础类型 / 编解码原语 / GBK 解码
    frame.zig                   请求与响应帧 / zlib / 增量解码器
    gbk_table.bin               GBK→Unicode 紧凑码表（47,880 字节）
    cmd/                        各命令实现
      registry.zig              命令号注册表
      session.zig  security.zig  klines.zig  minutes.zig  trades.zig
      auctions.zig  quotes.zig  resources.zig  limits.zig
      money_flow.zig  corporate.zig
docs/
  PROJECT.md                    项目详解（协议字段、分层、测试策略与限制）
```

## 构建与测试

```bash
zig build            # 生成 zig-out/lib/libzigtdx.a 与 zig-out/bin/zigtdx-cli
zig build test       # 运行 57 个单元测试
zig fmt --check src build.zig
```

## 作为 Zig 依赖使用

在你的 `build.zig.zon` 中添加依赖：

```zig
.dependencies = .{
    .zigtdx = .{ .path = "../zigtdx" },
},
```

在 `build.zig` 中把模块暴露给可执行文件或库：

```zig
const zigtdx_dep = b.dependency("zigtdx", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigtdx", zigtdx_dep.module("zigtdx"));
```

然后在代码中导入：

```zig
const std = @import("std");
const tdx = @import("zigtdx");
```

## 快速开始

### 1. 只做协议编解码（自备传输层）

```zig
const allocator = std.heap.page_allocator;

// 构造 0x044E 代码数量请求帧
var req = try tdx.security.countFrame(allocator, 1, .shenzhen, 20_260_519);
defer req.deinit(allocator);
var wire: std.ArrayList(u8) = .empty;
defer wire.deinit(allocator);
try req.encode(allocator, &wire);
// 将 wire.items 发送到行情服务器

// 解码响应帧
var frame = try tdx.frame.decodeResponse(allocator, raw, tdx.frame.MAX_RESPONSE_PAYLOAD_SIZE);
defer frame.deinit(allocator);

// 按命令解析载荷
const count = try tdx.security.parseCount(frame.data);
```

### 2. 使用内置 TCP 客户端

```zig
const allocator = std.heap.page_allocator;

var threaded = std.Io.Threaded.init(allocator, .{});
defer threaded.deinit();

var client = try tdx.Client.connect(allocator, threaded.io(), "116.205.183.150:7709", .{});
defer client.deinit();

const code = try tdx.NormalizedCode.parse("sz000001");
const snapshots = try client.getSnapshots(&[_]tdx.NormalizedCode{code});
defer allocator.free(snapshots);
std.debug.print("现价 {d:.2}\n", .{snapshots[0].last_price});

// K线
var series = try client.getKlines(.{
    .code = code,
    .period = try tdx.KlinePeriod.normalize("day"),
    .start = 0,
    .count = 100,
    .adjust = .none,
    .anchor_date_raw = 0,
});
defer series.deinit(allocator);
```

`Client` 还提供 `open` / `close` / `request` / `handshake` / `heartbeat` / `pollPush`，以及 `getSecurityCount`、`getSecurityList`、`getLegacyQuotes`、`getRefresh`、`getCategoryQuotes`、`getTodayMinutes`、`getHistoricalMinutes`、`getRecentMinutes`、`getMinuteAux`、`getSparkline`、`getTodayTicks`、`getHistoricalTicks`、`getAuctionSeries`、`getSpecialLimits`、`getMoneyFlow` 等快捷方法。`default_hosts` 提供一组可轮换尝试的公共主机地址。

### 3. 高层解析门面 `Context`

```zig
var ctx = tdx.Context.init(allocator);
const snaps = ctx.parseSnapshots(frame.data, codes) catch |err| {
    std.debug.print("解析失败: {s}\n", .{tdx.errorName(err)});
    return;
};
defer ctx.freeSnapshots(snaps);
```

`Context` 为每个解析函数提供配对的 `freeXxx` 方法（例如 `freeHandshake`、`freeKlines`、`freeRefresh`、`freeCompanyCategories`、`freeCompanyContent`）。错误以 Zig 错误值返回，可用 `tdx.errorName(err)` 获取可读说明。

## 命令行工具

```bash
# 编码请求帧（十六进制输出）
./zig-out/bin/zigtdx-cli encode 0x000d 01

# 解码响应帧并打印 payload
./zig-out/bin/zigtdx-cli frame b1cb740000010000000004000d000500789ccb48cdc9c90700062c0215

# 实时快照（示例主站，可按需更换 host:port）
./zig-out/bin/zigtdx-cli quotes 116.205.183.150:7709 sz000001 sh600000

# K线
./zig-out/bin/zigtdx-cli kline 116.205.183.150:7709 sz000001 day 5

# 多命令冒烟（代码表/分时/分类行情/五档刷新等）
./zig-out/bin/zigtdx-cli smoke 116.205.183.150:7709
```

## API 模块速查

| 模块 | 命令 | 主要 API |
| --- | --- | --- |
| `session` | 0x0004 / 0x000D | `heartbeatFrame`, `handshakeFrame`, `parseHeartbeat`, `parseHandshake` |
| `security` | 0x044D / 0x044E | `countFrame`, `listFrame`, `parseCount`, `parseList`, `classifySecurity` |
| `klines` | 0x052D / 0x052B | `klinesFrame`, `delistedFrame`, `parseKlines`, `parseDelistedKlines` |
| `minutes` | 0x051B / 0x0537 / 0x0FB4 / 0x0FEB / 0x0FD1 | `todayFrame`, `historicalFrame`, `recentFrame`, `auxFrame`, `sparklineFrame` 及对应 `parse*` |
| `trades` | 0x0FC5 / 0x0FC6 | `todayFrame`, `historicalFrame`, `parseToday`, `parseHistorical` |
| `auctions` | 0x056A | `frameRequest`, `parse` |
| `quotes` | 0x053E / 0x0547 / 0x054B / 0x054C | `snapshotsFrame`, `legacyFrame`, `refreshFrame`, `categoryFrame` 及对应 `parse*` |
| `resources` | 0x06B9 / 0x02C5 | `fileContentFrame`, `parseFileContent`, `blockMetaFrame`, `parseBlockMeta` |
| `limits` | 0x0452 | `frameRequest`, `parse` |
| `money_flow` | 0x0FFC | `frameRequest`, `parse` |
| `corporate` | 0x000F / 0x0010 / 0x02CF / 0x02D0 | `capitalChangesFrame`, `financeBatchFrame`, `parseCapitalChanges`, `parseFinanceBatch`, `parseCompanyCategories`, `parseCompanyContent` |

### 内存所有权约定

- `RequestFrame`：由 `xxxFrame` / `frameRequest` 构造，调用 `frame.deinit(allocator)` 释放。
- `ResponseFrame`：由 `decodeResponse` 或 `Client.request` 返回，调用 `frame.deinit(allocator)` 释放。
- 解析结果：`KlineSeries`、`MinuteSeries`、`TradePage`、`AuctionSeries`、`RefreshPage`、`MoneyFlowBatch`、`CapitalBatch`、`FinanceBatch` 等使用各自的 `deinit(allocator)`；`[]Snapshot`、`[]LegacyQuote`、`[]SecurityCode` 等使用 `allocator.free(slice)` 或 `Context.freeXxx`。
- `ResponseFrameDecoder.feed` 返回的帧数组归调用方所有：每个帧调用 `deinit(allocator)`，数组本身调用 `allocator.free(frames)`。
- `HandshakeAck`、`HeartbeatAck`、`BlockMeta`、`CompanyInfoCategory` 与公司信息内容需要释放其内部字符串（推荐使用 `Context.freeXxx`）。

## 协议说明

- **请求帧**：12 字节头（`0x0C` + msg_id + control + 两个 length + msg_type）+ 负载；负载上限 65,533 字节。
- **响应帧**：16 字节头（`B1 CB 74 00` + control + msg_id + reserved + msg_type + zip_length + length）+ 负载；`zip_length != length` 时为 zlib 流，解压结果必须长度精确且无尾随数据。
- **增量解码**：`ResponseFrameDecoder` 支持逐字节喂入、前缀 `B1 CB 74 00` 重同步，并限制帧长、解压长度与重同步丢弃字节数。
- **私有编码**：varint（首字节 6 位 + 负号位 + 后续 7 位）、差分价格、紧凑浮点（成交量/成交额）、GBK 固定宽字段解码。
- **行情命令差异**：`0x054C` 基础快照、`0x0547` 增量刷新（整体 XOR 0x93，按代码标记切分变长记录）、`0x053E` 旧版完整五档快照三者解析器不可互换；解析时需传入与请求相同的代码列表。
- 更详细的字段布局、与上游模块的映射和限制见 [`docs/PROJECT.md`](docs/PROJECT.md)。

## 已知限制

- 客户端为同步阻塞模型；推送队列需调用方主动 `pollPush()` 消费，尚未实现自动重连与心跳调度。
- `corporate` 模块尚未提供 `Client` 快捷方法，可通过 `client.request()` + 对应 `cmd` 解析函数组合使用。
- GBK 码表覆盖双字节映射区，未映射字符会被跳过。
- 部分解析结构（如分类行情）只暴露常用字段，同时保留原始尾部字节。

## License

本项目采用仓库中的 **ELTDX Non-Commercial Learning and Data Research License**（见 [`LICENSE`](LICENSE)）：

- 仅允许个人学习、数据接口与格式研究等非商业用途；
- 禁止将本项目或其衍生作品用于商业服务、付费服务、生产服务、转售、行情数据分发、自动交易服务等；
- 使用本项目访问第三方服务器或获取数据时，风险与合规责任由使用者自行承担；
- 软件按 “AS IS” 提供，不附带任何明示或默示担保。

本项目非官方项目，与通达信及相关交易所、行情服务商无关联。请在遵守适用法律法规、交易所规则及第三方服务协议的前提下使用。
