/// mooniperf client: speaks the iperf3 wire protocol, drives the measured
/// phase, prints iperf3-style interval/summary output or a `-J` JSON @report.
///
/// Data tasks update per-stream counters on the event loop. The reporter
/// samples those counters and freezes the measurement before result exchange.
///
/// Data I/O is scoped to the measurement task group. The control connection
/// remains open through the result exchange.

///|
/// Version string announced in parameters and reports.
pub const VERSION : String = "mooniperf 0.1.11"

///|
pub(all) struct ClientConfig {
  host : String
  port : Int32
  /// Duration of the measured window in seconds (-t).
  time : Int32
  /// Warm-up seconds excluded from results (-O).
  omit : Int32
  /// Interval length in seconds (-i).
  interval : Double
  /// Parallel streams (-P).
  parallel : Int32
  /// Reverse mode (-R): the server sends, we receive.
  reverse : Bool
  /// UDP test (-u).
  udp : Bool
  /// UDP target bitrate in bits/s (-b); 0 = iperf3 default 1 Mbit/s.
  bandwidth : Int64
  /// Block size (-l); 0 = protocol default.
  blksize : Int32
  /// Total byte limit (-n); 0 = unlimited.
  num_bytes : Int64
  /// Total block limit (-k); 0 = unlimited.
  blockcount : Int64
  /// Window size (-w): accepted but not applied (no setsockopt yet).
  window : Int32
  /// --get-server-output: ask the server to send its summary text back.
  get_server_output : Bool
  /// JSON output (-J).
  json : Bool
}

///|
/// Per-stream client-side counters, keyed by stream id.
priv struct CStats {
  bytes : Map[Int32, Int64]
  packets : Map[Int32, Int64]
  jitter : Map[Int32, Double]
}

///|
fn CStats::new() -> CStats {
  { bytes: Map([]), packets: Map([]), jitter: Map([]), }
}

///|
/// Live counters for one data task. Reads and writes run on the same event loop.
priv struct ClientStream {
  counts : @stats.TransferCounter
  mut jitter : Double
  mut finished_at : Int64?
}

///|
/// A recorded reporting interval (for the `-J` report).
priv struct IRecord {
  socket : Int32
  start : Double
  end : Double
  bytes : Int64
  packets : Int64
  omitted : Bool
}

///|
/// Run a client test; returns the process exit code.
pub async fn run_client(
  cfg : ClientConfig,
  connect_timeout? : Int32,
  udp_counters_64bit? : Bool = false,
) -> Int32 {
  let blksize = effective_blksize(cfg)
  if udp_counters_64bit && (!cfg.udp || blksize < @ctl.DATAGRAM_HEADER_SIZE_64) {
    err_line(cfg.json, "64-bit counters require UDP and at least 16 bytes per datagram")
    return 1
  }
  if !cfg.json {
    println("Connecting to host \{cfg.host}, port \{cfg.port}")
  }
  let addr = match
    (Some(@socket.Addr::resolve(cfg.host, port=cfg.port)) catch { _ => None }) {
    Some(a) => a
    None => {
      err_line(cfg.json, "unable to resolve address \{cfg.host}")
      return 1
    }
  }
  let conn = connect_tcp(addr, connect_timeout)
  defer conn.close()
  let cookie = @ctl.new_cookie()
  @wire.write_cookie(conn, cookie)
  // PARAM_EXCHANGE: answer with our parameters.
  if !expect_state(conn, @ctl.PARAM_EXCHANGE, cfg.json) {
    return 1
  }
  let params = build_params(cfg, blksize)
  if udp_counters_64bit {
    params.udp_counters_64bit = 1
  }
  @wire.write_json_msg(conn, params.to_json())
  // CREATE_STREAMS: open the data connections.
  if !expect_state(conn, @ctl.CREATE_STREAMS, cfg.json) {
    return 1
  }
  let streams : Array[@socket.Tcp] = []
  let mut udp_sock : @socket.UdpServer? = None
  let mut data_closed = false
  defer {
    if !data_closed {
      cleanup_streams(streams, udp_sock)
    }
  }
  if cfg.udp {
    match udp_handshake(addr) {
      Some(ds) => udp_sock = Some(ds)
      None => {
        err_line(cfg.json, "UDP handshake failed")
        return 1
      }
    }
  } else {
    let mut i = 0
    while i < cfg.parallel {
      let c = connect_tcp(addr, connect_timeout)
      streams.push(c)
      @wire.write_cookie(c, cookie)
      if !cfg.json {
        let id = @ctl.stream_id(i + 1)
        println(
          "[  \{id}] local \{c.addr().to_string()} connected to \{cfg.host} port \{cfg.port}",
        )
      }
      i += 1
    }
  }
  // TEST_START then TEST_RUNNING from the server.
  if !expect_state(conn, @ctl.TEST_START, cfg.json) {
    return 1
  }
  if !expect_state(conn, @ctl.TEST_RUNNING, cfg.json) {
    return 1
  }
  if !cfg.json {
    println("[ ID] Interval           Transfer     Bitrate")
  }
  let t0 = @async.now()
  // When -n or -k is active, cfg.time is 0 (no time cap), so keep a 24h
  // safety deadline instead of expiring immediately at t0.
  let effective_time = if cfg.time > 0 { cfg.time } else { 86400 }
  let omit_end = t0 + cfg.omit.to_int64() * 1000L
  let deadline = omit_end + effective_time.to_int64() * 1000L
  // Each sender has its own share of the transfer limits.
  let live : Map[Int32, ClientStream] = Map([])
  let stream_count = if cfg.udp { 1 } else { streams.length() }
  for index in 0..<stream_count {
    live[@ctl.stream_id(index + 1)] = {
      counts: @stats.TransferCounter::new(omit_end),
      jitter: 0.0,
      finished_at: None,
    }
  }
  // Effective send target: -b not given -> UDP 1 Mbit/s / TCP unlimited;
  // -b 0 -> unlimited; -b >0 paces both UDP and TCP.
  let br = send_bitrate(cfg.bandwidth, cfg.udp)
  let (st, intervals, end_t) = @async.with_task_group(g => {
    // --- data tasks ---
    if cfg.udp {
      match udp_sock {
        Some(ds) =>
          if cfg.reverse {
            spawn_udp_receiver(
              g,
              live[1],
              ds,
              blksize,
              params.udp_counters_64bit == 1,
              omit_end,
              deadline,
            )
          } else {
            spawn_udp_sender(
              g,
              live[1],
              ds,
              addr,
              blksize,
              br,
              t0,
              deadline,
              cfg.num_bytes,
              cfg.blockcount,
              udp_counters_64bit,
            )
          }
        None => ()
      }
    } else {
      let pattern = if cfg.reverse { b"" } else { @ctl.make_payload(blksize) }
      let mut i = 0
      while i < streams.length() {
        let c = streams[i]
        let id = @ctl.stream_id(i + 1)
        if cfg.reverse {
          spawn_tcp_receiver(g, live[id], c, blksize, deadline)
        } else {
          spawn_tcp_sender(
            g,
            live[id],
            c,
            t0,
            deadline,
            pattern,
            stream_limit(cfg.num_bytes, streams.length(), i),
            stream_limit(cfg.blockcount, streams.length(), i),
            br,
          )
        }
        i += 1
      }
    }
    reporter_loop(live, cfg, t0, deadline, omit_end)
  })
  let seconds = (end_t - omit_end).max(0L).to_double() / 1000.0
  // The task group has joined its pending reads and writes. Close forward
  // sockets to signal EOF; keep reverse receive sockets open until the peer
  // processes TEST_END and finishes sending.
  if !cfg.reverse {
    cleanup_streams(streams, udp_sock)
    data_closed = true
  }
  @wire.write_state(conn, @ctl.TEST_END)
  // --- EXCHANGE_RESULTS: client sends its results first ---
  if !expect_state(conn, @ctl.EXCHANGE_RESULTS, cfg.json) {
    1
  } else {
    @wire.write_json_msg(conn, client_results(cfg, st, seconds).to_json())
    let server_results = match @wire.read_json_msg(conn) {
      Some(j) => @ctl.Results::from_json(j)
      None => {
        err_line(cfg.json, "no server results received")
        return 1
      }
    }
    if !expect_state(conn, @ctl.DISPLAY_RESULTS, cfg.json) {
      1
    } else {
      @wire.write_state(conn, @ctl.IPERF_DONE)
      if cfg.json {
        println(
          build_json_report(cfg, st, intervals, server_results, seconds).stringify(),
        )
      } else {
        print_final(cfg, st, server_results, seconds)
        // --get-server-output: surface the server's own summary after
        // ours, like iperf3 does (in -J mode it rides inside the report).
        if cfg.get_server_output && server_results.server_output_text != "" {
          println("")
          println("Server output:")
          println(server_results.server_output_text)
        }
      }
      0
    }
  }
}

///|
async fn connect_tcp(addr : @socket.Addr, timeout : Int32?) -> @socket.Tcp {
  match timeout {
    Some(ms) => @async.with_timeout(ms, () => @socket.Tcp::connect(addr))
    None => @socket.Tcp::connect(addr)
  }
}

///|
fn effective_blksize(cfg : ClientConfig) -> Int32 {
  if cfg.blksize > 0 {
    cfg.blksize
  } else if cfg.udp {
    @ctl.DEFAULT_UDP_BLKSIZE
  } else {
    @ctl.DEFAULT_TCP_BLKSIZE
  }
}

///|
/// Resolve the effective send target from `-b` (bits/s).
///
/// `-1` (option not given) falls back to iperf3's defaults: 1 Mbit/s for
/// UDP, unlimited for TCP. `0` means unlimited (iperf3 semantics, UDP
/// included), and any positive value paces both UDP and TCP with the
/// time-driven block schedule (`stats/target_datagrams`).
fn send_bitrate(bandwidth : Int64, udp : Bool) -> Int64 {
  if bandwidth >= 0L {
    bandwidth
  } else if udp {
    @ctl.DEFAULT_UDP_BANDWIDTH
  } else {
    0L
  }
}

///|
/// Split the byte or block budget exactly across the active streams.
/// A zero share is distinct from an unlimited stream.
fn stream_limit(total : Int64, streams : Int32, index : Int32) -> Int64? {
  if total <= 0L {
    return None
  }
  let count = streams.to_int64()
  let extra = if index.to_int64() < total % count { 1L } else { 0L }
  Some(total / count + extra)
}

///|
/// Build the PARAM_EXCHANGE parameters from the client config.
fn build_params(cfg : ClientConfig, blksize : Int32) -> @ctl.Params {
  let p = @ctl.Params::default_params()
  p.tcp = !cfg.udp
  p.udp = cfg.udp
  p.omit = cfg.omit
  p.time = cfg.time
  p.num = cfg.num_bytes
  p.blockcount = cfg.blockcount
  p.parallel = cfg.parallel
  p.reverse = cfg.reverse
  p.window = cfg.window
  p.len = blksize
  // iperf3 sends the bandwidth key only when the rate is set and non-zero
  // (send_parameters); -b 0 stays absent on the wire.
  p.bandwidth = if cfg.bandwidth > 0L { cfg.bandwidth } else { 0L }
  p.pacing_timer = @ctl.DEFAULT_PACING_TIMER
  p.get_server_output = if cfg.get_server_output { 1 } else { 0 }
  p.client_version = VERSION
  p
}

///|
/// UDP announce/reply handshake towards `addr`. Uses an unconnected
/// `UdpServer` socket with sendto/recvfrom because connected UDP datagrams
/// are not reliably delivered on the Windows event loop.
async fn udp_handshake(addr : @socket.Addr) -> @socket.UdpServer? {
  let usock = match
    (Some(@socket.UdpServer(@socket.Addr::parse("0.0.0.0:0"))) catch {
      _ => None
    }) {
    Some(d) => d
    None => return None
  }
  let ok2 = try {
    usock.sendto(@ctl.udp_connect_msg(), addr)
    true
  } catch {
    _ => false
  }
  if !ok2 {
    usock.close()
    return None
  }
  let buf : FixedArray[Byte] = FixedArray::make(65536, b'\x00')
  let mut ready = false
  let mut tries = 0
  while !ready && tries < 50 {
    let (n, _) = usock.recvfrom(buf, max_len=65536)
    if n <= 0 {
      break
    }
    if n >= 4 && @ctl.is_udp_connect_reply(@wire.bytes_of(buf, 4)) {
      ready = true
    }
    tries += 1
  }
  if ready {
    Some(usock)
  } else {
    usock.close()
    None
  }
}

///|
/// Print a runtime error line: plain "iperf3: error - ..." text, or a
/// machine-readable {"error": ...} JSON object in -J mode (iperf3 routes
/// errors through iperf_err, which emits JSON when output is JSON).
fn err_line(json : Bool, msg : String) -> Unit {
  if json {
    println(@ctl.jobj([("error", @ctl.jstr(msg))]).stringify())
  } else {
    println("iperf3: error - \{msg}")
  }
}

///|
/// Read one state byte and handle the error states; `true` when the wanted
/// state arrived.
async fn expect_state(conn : @socket.Tcp, want : Int32, json : Bool) -> Bool {
  match @wire.read_state(conn) {
    Some(s) =>
      if s == want {
        true
      } else if s == @ctl.SERVER_ERROR {
        // -2 followed by two big-endian u32 words (i_errno, errno). The
        // i_errno is an iperf3 wire code; render its documented text like
        // iperf3's iperf_strerror would.
        match @wire.read_n(conn, 8) {
          Some(payload) => {
            let (i_errno, errno) = @ctl.decode_server_error_body(payload)
            match @ctl.i_errno_to_text(i_errno) {
              Some(text) => err_line(json, text)
              None => err_line(json, "server error \{i_errno} (errno \{errno})")
            }
            false
          }
          None => {
            err_line(json, "server closed the control connection")
            false
          }
        }
      } else if s == @ctl.ACCESS_DENIED {
        err_line(json, "the server is busy running a test. try again later")
        false
      } else if s == @ctl.SERVER_TERMINATE {
        err_line(json, "the server has terminated")
        false
      } else {
        err_line(json, "unexpected state \{s}")
        false
      }
    None => {
      err_line(json, "control connection closed")
      false
    }
  }
}

///|
fn total_bytes(st : CStats) -> Int64 {
  let mut total = 0L
  for bytes in st.bytes.values() {
    total += bytes
  }
  total
}

///|
fn total_packets(st : CStats) -> Int64 {
  let mut total = 0L
  for packets in st.packets.values() {
    total += packets
  }
  total
}

///|
fn cleanup_streams(
  streams : Array[@socket.Tcp],
  udp_sock : @socket.UdpServer?,
) -> Unit {
  for c in streams {
    c.close()
  }
  match udp_sock {
    Some(ds) => ds.close()
    None => ()
  }
  ()
}

///|
/// TCP sender (forward mode): bulk writes until the deadline/limits, or
/// time-driven block pacing when `-b > 0` is set (iperf3 paces TCP too).
fn[T] spawn_tcp_sender(
  g : @async.TaskGroup[T],
  stream : ClientStream,
  c : @socket.Tcp,
  t0 : Int64,
  deadline : Int64,
  pattern : Bytes,
  byte_limit : Int64?,
  block_limit : Int64?,
  bitrate : Int64,
) -> Unit {
  g.spawn_bg(
    () => {
      let blksize = pattern.length()
      let counts = stream.counts
      let interval = @stats.pacing_interval_ms(bitrate, blksize)
      while true {
        let now = @async.now()
        if now >= deadline {
          break
        }
        let length = match byte_limit {
          Some(limit) if now >= counts.measurement_start =>
            (limit - counts.bytes).min(blksize.to_int64()).to_int()
          Some(0L) => 0
          _ => blksize
        }
        if length == 0 {
          break
        }
        if block_limit is Some(limit) && counts.packets >= limit {
          break
        }
        if bitrate > 0L {
          let (elapsed, sent, phase_end) = counts.pacing_window(t0, now, deadline)
          let target = @stats.target_datagrams(elapsed, bitrate, blksize)
          if sent >= target {
            @async.sleep(@stats.pacing_wait_ms(elapsed, sent, interval, phase_end - now))
            continue
          }
        }
        c.write(pattern[:length])
        counts.record(now, length.to_int64(), 1L)
      }
      stream.finished_at = Some(@async.now())
    },
    no_wait=true,
  )
  ()
}

///|
fn[T] spawn_tcp_receiver(
  g : @async.TaskGroup[T],
  stream : ClientStream,
  c : @socket.Tcp,
  blksize : Int32,
  deadline : Int64,
) -> Unit {
  g.spawn_bg(
    () => {
      let buf : FixedArray[Byte] = FixedArray::make(blksize, b'\x00')
      while true {
        let n = c.read(buf, max_len=blksize)
        let now = @async.now()
        if n <= 0 || now >= deadline {
          break
        }
        stream.counts.record(now, n.to_int64(), 0L)
      }
      stream.finished_at = Some(@async.now())
    },
    no_wait=true,
  )
  ()
}

///|
/// The wire sequence and pacing include all datagrams. Only the measured
/// window consumes the byte/block quota or contributes to the result.
fn[T] spawn_udp_sender(
  g : @async.TaskGroup[T],
  stream : ClientStream,
  ds : @socket.UdpServer,
  dst : @socket.Addr,
  blksize : Int32,
  bitrate : Int64,
  t0 : Int64,
  deadline : Int64,
  byte_limit : Int64,
  block_limit : Int64,
  counters64 : Bool,
) -> Unit {
  g.spawn_bg(
    () => {
      let buf : FixedArray[Byte] = FixedArray::make(blksize, b'x')
      let counts = stream.counts
      let mut sequence = 0L
      let interval = @stats.pacing_interval_ms(bitrate, blksize)
      while @async.now() < deadline {
        let now = @async.now()
        let (elapsed, sent, phase_end) = counts.pacing_window(t0, now, deadline)
        let mut batch = if bitrate > 0L {
          @stats.target_datagrams(elapsed, bitrate, blksize) - sent
        } else {
          1048576L
        }
        if batch <= 0L {
          @async.sleep(@stats.pacing_wait_ms(elapsed, sent, interval, phase_end - now))
          continue
        }
        while batch > 0L {
          let now = @async.now()
          if now >= phase_end {
            break
          }
          if (byte_limit > 0L && counts.bytes >= byte_limit) ||
            (block_limit > 0L && counts.packets >= block_limit) {
            stream.finished_at = Some(now)
            return
          }
          @ctl.stamp_datagram(buf, now, sequence + 1L, counters64~)
          let ok = try {
            ds.sendto(Bytes::from_array(buf), dst)
            true
          } catch {
            _ => false
          }
          if !ok {
            break
          }
          sequence += 1L
          batch -= 1L
          counts.record(now, blksize.to_int64(), 1L)
        }
        @async.sleep(1)
      }
      stream.finished_at = Some(@async.now())
    },
    no_wait=true,
  )
  ()
}

///|
fn[T] spawn_udp_receiver(
  g : @async.TaskGroup[T],
  stream : ClientStream,
  ds : @socket.UdpServer,
  blksize : Int32,
  counters64 : Bool,
  omit_end : Int64,
  deadline : Int64,
) -> Unit {
  g.spawn_bg(
    () => {
      let rcv = @stats.UdpReceiver::new()
      let buf : FixedArray[Byte] = FixedArray::make(blksize, b'\x00')
      while true {
        let (n, _) = ds.recvfrom(buf, max_len=blksize)
        let now = @async.now()
        if n <= 0 || now >= deadline {
          break
        }
        match @ctl.decode_datagram_buffer(buf, n, counters64) {
          Some((sec, usec, pcount)) => {
            let sent_ms = sec.to_int64() * 1000L + (usec / 1000).to_int64()
            let transit = (now - sent_ms).to_double() / 1000.0
            rcv.set_omitting(now < omit_end)
            rcv.on_datagram(pcount, transit, n)
            stream.counts.record(now, n.to_int64(), 1L)
            if now >= omit_end {
              stream.jitter = rcv.jitter_ms()
            }
          }
          None => ()
        }
      }
      stream.finished_at = Some(@async.now())
    },
    no_wait=true,
  )
  ()
}

///|
fn record_interval(
  live : Map[Int32, ClientStream],
  previous : Map[Int32, @stats.Snapshot],
  records : Array[IRecord],
  cfg : ClientConfig,
  t0 : Int64,
  start : Int64,
  end : Int64,
  omitted : Bool,
) -> Unit {
  let start_s = (start - t0).to_double() / 1000.0
  let end_s = (end - t0).to_double() / 1000.0
  let mut aggregate_bytes = 0L
  for id, stream in live {
    let counts = stream.counts
    let snap = if omitted {
      @stats.Snapshot::new(end, counts.warmup_bytes, counts.warmup_packets)
    } else {
      @stats.Snapshot::new(end, counts.bytes, counts.packets)
    }
    let prior = previous.get(id).unwrap_or(@stats.Snapshot::new(start, 0L, 0L))
    let d = @stats.Delta::between(prior, snap)
    aggregate_bytes += d.bytes
    if cfg.json {
      records.push({
        socket: id,
        start: start_s,
        end: end_s,
        bytes: d.bytes,
        packets: d.packets,
        omitted,
      })
    } else if !omitted {
      let omit = cfg.omit.to_double()
      let prefix = @report.interval_prefix(id, start_s - omit, end_s - omit)
      let bytes = @report.pad_right(@report.fmt_bytes(d.bytes), 13)
      println(prefix + bytes + @report.fmt_bps(d.bits_per_second))
    }
    previous[id] = snap
  }
  if !cfg.json && !omitted && live.length() > 1 {
    let omit = cfg.omit.to_double()
    let prefix = @report.sum_interval_prefix(start_s - omit, end_s - omit)
    let bytes = @report.pad_right(@report.fmt_bytes(aggregate_bytes), 13)
    let rate = @report.fmt_bps(@stats.bits_per_second(aggregate_bytes, end_s - start_s))
    println(prefix + bytes + rate)
  }
}

///|
/// Cut reporting intervals at the warm-up boundary and at the measured end.
/// Measurements use the sampled time, including a final fractional interval.
async fn reporter_loop(
  live : Map[Int32, ClientStream],
  cfg : ClientConfig,
  t0 : Int64,
  deadline : Int64,
  omit_end : Int64,
) -> (CStats, Array[IRecord], Int64) {
  let records : Array[IRecord] = []
  let mut previous : Map[Int32, @stats.Snapshot] = Map([])
  let interval_ms = (cfg.interval * 1000.0).to_int64().max(1L)
  let block_size = effective_blksize(cfg).to_int64()
  let mut start = t0
  let mut end = t0
  let mut finished = false
  while !finished {
    let now = @async.now()
    let mut completed = 0
    let mut last_done = t0
    let mut bytes = 0L
    let mut packets = 0L
    for stream in live.values() {
      if stream.finished_at is Some(at) {
        completed += 1
        last_done = last_done.max(at)
      }
      bytes += stream.counts.bytes
      packets += stream.counts.packets
    }
    let all_done = completed == live.length()
    // TCP reads can split or coalesce writes. Count complete blocks from the
    // bytes received, while UDP keeps the datagram count directly.
    let received_blocks = if cfg.udp { packets } else { bytes / block_size }
    let remote_limit_hit = cfg.reverse &&
      (
        (cfg.num_bytes > 0L && bytes >= cfg.num_bytes) ||
        (cfg.blockcount > 0L && received_blocks >= cfg.blockcount)
      )
    end = if all_done { last_done.min(deadline) } else { now.min(deadline) }
    // Give forward writes already in flight a short time to finish before
    // closing their sockets. The accounting window still ends at the deadline.
    let expired = now >= deadline && (cfg.reverse || now >= deadline + 100L)
    finished = expired || all_done || remote_limit_hit
    if start < omit_end && end >= omit_end {
      record_interval(live, previous, records, cfg, t0, start, omit_end, true)
      previous = Map([])
      start = omit_end
    }
    if end > start &&
      (finished || (end < deadline && end - start >= interval_ms)) {
      record_interval(
        live,
        previous,
        records,
        cfg,
        t0,
        start,
        end,
        start < omit_end,
      )
      start = end
    }
    if !finished {
      let phase_end = if start < omit_end { omit_end } else { deadline }
      let until_report = interval_ms - (now - start)
      @async.sleep(until_report.min(phase_end - now).min(25L).max(1L).to_int())
    }
  }
  let st = CStats::new()
  for id, stream in live {
    st.bytes[id] = stream.counts.bytes
    st.packets[id] = stream.counts.packets
    st.jitter[id] = stream.jitter
  }
  (st, records, end)
}

///|
/// Exchange only measured counters and a duration relative to the end of warm-up.
fn client_results(
  cfg : ClientConfig,
  st : CStats,
  seconds : Double,
) -> @ctl.Results {
  let streams : Array[@ctl.StreamResult] = []
  for id, bytes in st.bytes {
    streams.push({
      id,
      bytes,
      retransmits: -1L,
      jitter: mgetd(st.jitter, id, 0.0),
      errors: -1L,
      omitted_errors: 0L,
      packets: if cfg.udp {
        mget64(st.packets, id, 0L)
      } else {
        -1L
      },
      omitted_packets: 0L,
      start_time: 0.0,
      end_time: seconds,
    })
  }
  if streams.is_empty() {
    streams.push(empty_stream())
  }
  {
    cpu_util_total: 0.0,
    cpu_util_user: 0.0,
    cpu_util_system: 0.0,
    sender_has_retransmits: 0L,
    streams,
    // The client never rides its own summary in the results JSON; only
    // the server does that (when --get-server-output was requested).
    server_output_text: "",
  }
}

///|
fn empty_stream() -> @ctl.StreamResult {
  {
    id: 1,
    bytes: 0L,
    retransmits: -1L,
    jitter: 0.0,
    errors: -1L,
    omitted_errors: 0L,
    packets: -1L,
    omitted_packets: 0L,
    start_time: 0.0,
    end_time: 0.0,
  }
}

///|
fn mget64(m : Map[Int32, Int64], k : Int32, d : Int64) -> Int64 {
  match m.get(k) {
    Some(v) => v
    None => d
  }
}

///|
fn mgetd(m : Map[Int32, Double], k : Int32, d : Double) -> Double {
  match m.get(k) {
    Some(v) => v
    None => d
  }
}
