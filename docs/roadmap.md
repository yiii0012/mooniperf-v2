# mooniperf 路线图

v0.1 已交付的能力见 [README](../README.md)。以下按优先级列出后续计划，
以及 v0.1 明确禁用/降级项的技术原因，供评审与贡献者参考。

## v0.2 计划

1. **`-w` 窗口、重传/RTT 统计**：需要 setsockopt/getsockopt FFI
   （`SO_RCVBUF`/`SO_SNDBUF`、`TCP_INFO`），moonbitlang/async 尚未暴露。

2. **微秒级 UDP 时间戳**：事件循环时钟为毫秒精度，报文头时间戳分辨率受限；
   需要单调高精度时钟接口。

3. **`--bidir` 双向模式**、**CPU 利用率统计**
   （`getrusage` FFI）。（`--get-server-output` 已在 v0.1.2 交付。）

4. **服务器并发多测试**：v0.1 一次只服务一个客户端（顺序处理，iperf3 默认
   也是单测试模型，但 iperf3 有 `--json` 输出的异步 option）；后续引入
   连接级任务隔离。

## 反向模式

- `-R` 模式由服务端发送 TCP 或 UDP 数据。v0.1.11 客户端在进入 `TEST_END`
  前等待数据任务退出，完成 `IPERF_DONE` 后关闭反向数据套接字。Windows 上
  挂起的套接字读操作由任务组取消并回收。CI 检查三平台回环与 Linux 上的 iperf3 互操作。

## 更远

- `-Z` zerocopy、`--repeating-payload`、`--fq-rate` 匀速器对齐
- AUTH（`--username`/`--rsa-public-key`）
- 拥塞控制字符串上报（`congestion_used`）
- 大规模 `-P`（>128）的调度策略与内存上限

## 已知偏差（与 iperf3 的差异清单）

| 项 | iperf3 | mooniperf v0.1 | 影响 |
|---|---|---|---|
| UDP 时间戳分辨率 | 微秒 | 毫秒（事件循环时钟） | 抖动为差分量纲，不影响互操作 |
| 重传统计 | TCP_INFO | 恒为 -1（未测量） | 显示 0 列，协议兼容 |
| CPU 利用率 | getrusage | 恒为 0 | JSON 字段保留 |
| 流 id 显示 | 按实现 | 1 基序号（与 iperf3 `iperf_add_stream` 一致） | 无 |
