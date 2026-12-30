# 更新日志

本项目遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 风格，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [0.1.11] - 2026-12-30

- 修复 Windows 上 TCP 和 UDP 反向测试的收尾超时。客户端先取消并等待数据任务退出，再通过控制连接交换结果，最后关闭反向数据套接字。
- 反向 TCP 服务端收到结束信号后停止发送并关闭数据连接，让仍在读取数据的客户端可以继续交换结果。
- 反向 TCP 按每块字节数换算已接收的块数，达到 `-k` 配额后结束测试。使用 `-n` 或 `-k` 时，服务端跟随客户端的结束信号。
- CI 在 Windows、Linux、macOS 运行反向回环，并在 Linux 检查与 iperf3 的两个搭配方向。用例覆盖 TCP 单流、多流、UDP、64 位 UDP 包序号、预热和块数结束条件。
- 包含并行 TCP 字节配额与汇总、`--one-off`、`--connect-timeout`、64 位 UDP 包序号及发送缓冲复用等改进。

## [0.1.10] - 2026-12-19

- 在 TCP 和 UDP 数据任务内按本地预热边界分别累加字节与包数，发送端和接收端汇总只使用测量阶段的计数。
- 报告区间在预热边界切分，JSON 保留 `omitted` 标记并补齐最后一个测量区间。吞吐量使用数据测量时长，剔除预热和控制通道的结果交换等待。
- 正向字节与块数限额从预热结束后开始扣减。UDP 抖动在测量开始时重置，包序号连续。
- CI 增加固定速率回环与 iperf3 双向对照，检查字节总量、测量时间和跨预热边界的报告区间。

## [0.1.9] - 2026-12-19

- 修复正向 TCP 测试的 `-k` 并行块数分配。各流的配额之和等于请求的总块数，发送端全部结束后立即进入结果交换。
- 修复 `-R` 的收发汇总，文本和 JSON 按实际收发方向报告吞吐量，UDP 丢包按发送包数减去接收包数计算。
- 文本模式即时打印区间统计，无需在内存中保留全部区间记录。
- CI 校验并行块数与反向汇总。互操作脚本在两个实现之间分别校验成功的 JSON 报告。

## [0.1.8] - 2026-12-07

### 新增

- **`-R` 反向模式启用**：协议状态机（TCP + UDP）已在 v0.1 实现并通过
  mooniperf↔mooniperf 自测，现从 CLI 层正式启用。服务器收到
  `PARAM_EXCHANGE.reverse` 后由 `spawn_tcp_sender`/`spawn_udp_sender`
  主动发送，客户端以 `spawn_*_receiver` 接收。与真实 iperf3 的 `-R`
  互操作在 Windows 事件循环下仍有已知边界问题（见 docs/roadmap.md）。

### 重构

- **消除 `make_payload`/`stamp_datagram` 代码重复**：这两个函数此前在
  `client/client.mbt` 和 `server/server.mbt` 中各有一份完全相同的定义。
  现提取到 `ctl/payload.mbt` 作为 `pub fn`，client 和 server 统一通过
  `@ctl.make_payload`/`@ctl.stamp_datagram` 调用，减少维护负担。

### 测试

- 58 项测试全部通过（无新增；现有测试同步更新调用路径）。

## [0.1.7] - 2026-12-07

### 修复（测量准确性/健壮性）

- **客户端 UDP sender 在 `sendto` 失败时仍计入字节（吞吐虚高）**：
  `spawn_udp_sender` 中 `pcount` 和 `sent` 在 `sendto` 调用前就递增，
  即使发送失败（抛异常被 catch）仍计入了字节数和包数。这导致报告的
  吞吐偏高，且 `pcount` 序列号出现空洞——接收方会将未实际发送的
  序列号计入丢包。现改为仅在 `sendto` 成功后才递增 `pcount`/`sent`。
- **服务端 `all_done` 只检查 map 大小不检查值（统计丢失）**：
  `TestStats::all_done` 原实现仅检查 `done.length() >= nstreams`，不检查
  `done[id]` 的值是否为 `true`。由于 `drain` 在收到 `Prog` 时设置
  `done[id] = false`，只要有 `nstreams` 个流发过一次 `Prog`（尚未完成），
  `all_done` 就返回 `true`，导致 settle 循环过早退出，丢失数据任务的
  最终 `Prog`/`Done` 消息。现改为检查所有 `done[id]` 是否为 `true`。
- **服务端 UDP sender 的 `pcount` 在 `sendto` 失败时仍递增（丢包误报）**：
  `spawn_udp_sender` 中 `pcount` 在 `sendto` 之前递增，失败后 `break`
  导致 `pcount` 多算了 1，产生序列号空洞，接收方误报丢包。现改为在
  `sendto` 成功后才递增 `pcount`。
- **`window` 为负时的显示/计算问题**：当测试在预热阶段就终止
  （`elapsed < omit`），`window = elapsed - omit` 为负，导致
  `interval_prefix` 显示负区间（如 "5.00-3.00 sec"）和 JSON 报告中
  出现负的 `seconds` 字段。现对 `window` 和 `interval_prefix` 的
  `end` 参数做 clamp（`end >= start`），确保不会出现负值。

### 测试

- 新增 4 项回归测试（54 → 58，全部通过）：`all_done` 值检查（3 项）、
  `interval_prefix` 负区间 clamp（1 项）。

## [0.1.6] - 2026-12-07

### 修复（安全/健壮性）

- **JSON 消息负长度崩溃漏洞（DoS）**：`wire/read_json_msg` 用 `get_u32_be`
  解析 4 字节大端长度前缀，返回值为有符号 Int32。当高位为 1（如
  0x80000000）时解码为负数，绕过 `n > MAX` 上限检查（负数 < 正数），
  随后 `FixedArray::make(负数)` 导致进程崩溃。恶意对端只需发送一个
  高位为 1 的长度前缀即可远程崩溃客户端或服务器。现增加 `n < 0` 拒绝
  检查；`read_n` 同步增加负数防御。
- **服务器不校验客户端 `parallel`（DoS）**：服务器从 PARAM_EXCHANGE JSON
  取 `parallel` 后未限制上限，恶意客户端可发送 `parallel=1000000` 迫使
  服务器尝试接受上百万个 TCP 数据连接，耗尽文件描述符与内存。新增
  `validate_client_params` 将 `parallel` 限制在 [1, 128]（与 CLI 一致）。
- **`omit + time` 整数溢出**：服务器不校验客户端传来的 `omit`/`time`，
  `total_seconds = omit + time` 可溢出 Int32 产生错误的（过去的）
  deadline，导致测试立即结束或无限挂起。现将两者各自限制在 [0, 86400]，
  并增加溢出防御检查。

### 测试

- 单元测试 50 → 54：`get_u32_be` 高位返回负数（说明防护必要性）、
  `validate_client_params` 拒绝极端 parallel/omit/time 及溢出组合。

[0.1.6]: https://github.com/yiii0012/mooniperf/compare/0.1.5...0.1.6

## [0.1.5] - 2026-12-07

### 修复

- **`-O`（omit 预热）阶段不再计入最终吞吐结果**：此前汇总吞吐（sender /
  receiver 行、`-J` 的 `sum_sent`/`sum_received`/`end.streams`、服务器
  `server_output_text`）使用的是**包含预热阶段的累计字节**除以**剔除预热
  后的测量时长**，分子多算、分母少算，导致使用 `-O` 时报告吞吐系统性偏高。
  现在在预热结束时刻为每条流快照累计字节/包计数（omit baseline），汇总时
  以 `最终值 - baseline` 得到真实测量窗口内的数据，与 iperf3 的
  `iperf_reset_stats` 语义一致。客户端 `reporter_loop` 在轮询时捕获基线，
  服务端四个数据任务（TCP 收/发、UDP 收/发）在跨越 `omit_end` 时上报
  `OmitBase` 消息；`-O 0`（无预热）时基线为零，减法为空操作，不影响
  无 omit 的测试结果。UDP 丢包统计同步改为仅统计测量窗口内的发送/接收包。

### 测试

- 单元测试 44 → 50：新增客户端 `OmitBase` 基线快照与
  `total_omit_bytes`/`total_omit_packets` 求和测试、服务端
  `stats_bytes_after_omit`/`stats_packets_after_omit` 减法测试（含
  omit=0 空基线退化为全量的边界）。

[0.1.5]: https://github.com/yiii0012/mooniperf/compare/0.1.4...0.1.5

## [0.1.4] - 2026-11-28

### 新增

- **CLI 参数解析对齐 iperf3（src/units.c）**：`-b` 的 K/M/G/T 后缀按
  `unit_atof_rate` 用十进制（10^3）倍率并支持小数（`-b 1.5M`）；`-n`/`-k`/
  `-l`/`-w` 按 `unit_atoi` 用二进制（2^10）倍率并支持小数（`-n 32M` 现为
  32×1024² 字节，与 iperf3 一致）。实测 iperf3 3.1.3 + 核对其 master
  units.c 后对齐。
- **`-t`/`-n`/`-k` 三选一**：与 iperf3 相同，任意两个端条件同用即以
  `only one test end condition (-t, -n, -k) may be specified` 拒绝
  （IEENDCONDITIONS，实测 iperf3 3.1.3 行为一致）；`-t` 上限 86400 秒。
- **`-J` 模式错误输出为 JSON**：参数错误与运行期错误以
  `{"error": "..."}`（正确转义）输出，可被机器解析，替代此前的纯文本。
- **服务器参数交换失败时回 `SERVER_ERROR`**：参数 JSON 读取失败不再静默
  断开，而是回 `SERVER_ERROR + (i_errno=114/IERECVPARAMS, errno)`，与
  iperf3 服务器行为一致；客户端收到 `SERVER_ERROR` 时按 iperf3 的
  `iperf_strerror` 文案渲染（71 条 i_errno 文案取自 iperf3 3.1.3
  src/iperf_error.c，见 `ctl/ierrno.mbt`）。
- **CI 新增真实 iperf3 互操作矩阵**：`scripts/interop.sh` 在 CI 中把
  mooniperf 与发行版 iperf3（ubuntu 的 apt 包）双向对测（TCP -P 1/2/3、
  UDP、`-J` 报告 JSON 合法性、`-O`/`-n`/`-k`、`--get-server-output`、
  CLI 误用拒绝），每次推送即回归 3.x 线上兼容性。

### 变更

- **UDP 默认速率对齐 iperf3 的 `UDP_RATE`**：未给 `-b` 时 UDP 目标从
  1000000 修正为 1048576 bits/s（iperf3 src/iperf.h 定义 `1024 * 1024`），
  默认 `-u` 测试现与 iperf3 一样报约 1.05 Mbits/sec。
- CI 的工具链安装重构为复合 action（`.github/actions/setup-moonbit`），
  `build` 矩阵与 `interop` 任务共用。

### 测试

- 单元测试 39 → 43：小数/二进制倍率解析（`parse_rate`/`parse_bytes`）、
  端条件互斥（`end_condition_error`）、`SERVER_ERROR` body 编码往返、
  i_errno 文案抽查；UDP 默认速率断言更新为 1048576。

[0.1.4]: https://github.com/yiii0012/mooniperf/compare/0.1.3...0.1.4

## [0.1.3] - 2026-11-28

### 变更

- **工具链基线提升到 moonc 1.0.0-rc1**：`moon check` / `moon test` /
  `moon build` 全部在 moonc 1.0.0-rc1（2026-11-26）下验证通过；
  CI 在每次运行中打印解析到的编译器版本以便追溯。
- CI（Windows）：moonbitlang/async 的 Windows C stub 需要 MSVC 工具链
  （MinGW 下 `event_bus.c` 直接 `#error`），CI 显式挂载 runner 预装的
  VS 构建环境（`ilammy/msvc-dev-cmd`），与 moonbitlang/async 官方 CI 一致；
  同时关闭 Windows 检出的自动 CRLF。
- 源码统一用 1.0.0-rc1 工具链的 `moon fmt` 重新格式化（纯风格，无语义变化）。

### 测试

- 单元测试 36 → 39：新增 `wire` 包纯函数测试（cookie/字节比较语义、
  `bytes_of` 的越界钳制）与 `Params::bitrate` 的 iperf3 限速默认值语义
  （`-b` 未给 / `-b 0` / 显式速率、预热窗口折算）。

### 修复

- 文档：修正 `ctl_test.mbt` 头注释里残留的旧模块名。

[0.1.3]: https://github.com/yiii0012/mooniperf/compare/0.1.2...0.1.3

## [0.1.2] - 2026-11-22

### 新增

- **TCP `-b` 限速**：与 UDP 共用时间驱动块步进调度器（`stats/target_datagrams`），
  对齐 iperf3 的 TCP pacing；实测 `-b 10M` 报告 9.6 Mbit/s（±4%）。
- **UDP `-b 0` 不限速**：遵循 iperf3 语义；未给 `-b` 时 UDP 仍默认 1 Mbit/s。
- **`--get-server-output`**：客户端请求后，服务器把最终摘要以
  `server_output_text` 随结果 JSON 回传（文本模式打印、`-J` 内嵌报告），
  与真实 iperf3（3.1.3）双向验证。
- `-p` 端口范围校验（1–65535），非法参数非零退出码拒绝。

### 测试

- 单元测试 33 → 36（server_output_text 往返、get_server_output 键存在语义、
  限速哨兵值解析）；新增 10 例功能探针全通过；13 例互操作矩阵与 22 例边界
  探针回归无变化。

[0.1.2]: https://github.com/yiii0012/mooniperf/compare/0.1.1...0.1.2

## [0.1.1] - 2026-11-21

### 修复

- **协议对齐真实 iperf3**：流 id 序列复刻 `iperf_add_stream` 的 1,3,4,5… 规则
  （`-P > 1` 时普通 1..N 编号会被真实对端以 `stream has an invalid id` 拒绝）；
  参数 JSON 遵循 iperf3 的"键存在即激活"语义（发送 `"udp": false` 会把测试
  切成 UDP）；服务器结果回显客户端声明的流 id，对 id 规则变化保持鲁棒。
- 数据连接 cookie 逐字节比对（`strcmp` 语义），不匹配回 `ACCESS_DENIED`。

### 新增

- 与真实 iperf3（3.1.3）的双向互操作矩阵：TCP `-P 1/2/3`、UDP、`-J`、`-O`、
  `-n` 共 13 例全部通过（`docs/protocol.md`）。
- 边界测试：限速解析、流 id 序列、Int64 溢出防护、封帧长度上限、
  `SERVER_ERROR` 越界读取等（单元测试 22 → 33）。
- CI 扩展到 Linux / Windows / macOS 三平台，并在干净 runner 上做回环冒烟测试。

### 已知限制（v0.1.1 仍存在）

- `-R` 反向模式在 CLI 层禁用（Windows 事件循环边界问题，见
  [docs/roadmap.md](docs/roadmap.md)）；UDP `-u` 暂为单流。

## [0.1.0] - 2026-11-20

### 新增

- iperf3 线上协议实现：控制连接（37 字节 cookie、状态字节、长度前缀 JSON）、
  TCP 数据连接、UDP 报文头与握手、RFC 1889 抖动估计、丢包/乱序统计。
- 客户端/服务器完整测试流：参数交换、多流（`-P`）、预热（`-O`）、字节/块数
  限制（`-n`/`-k`）、时间驱动 UDP 步进限速（1 Mbit/s 到数百 Mbit/s 精确）。
- iperf3 风格的人类可读输出与 `-J` JSON 报告。
- mooncakes.io 首发 `yiii0012/mooniperf@0.1.0`。

[0.1.1]: https://github.com/yiii0012/mooniperf/compare/0.1.0...0.1.1
[0.1.0]: https://github.com/yiii0012/mooniperf/releases/tag/0.1.0
