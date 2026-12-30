/// mooniperf server: speaks the iperf3 wire protocol on a TCP control
/// connection (plus UDP for `-u` tests) and measures the receiving side.
///
/// Protocol flow (forward mode, matching iperf3's iperf_server_api.c):
///   1. accept ctl connection, read the 37-byte cookie
///   2. send PARAM_EXCHANGE, read the parameters JSON
///   3. accept data connections (cookie check, ACCESS_DENIED on mismatch),
///      or complete the UDP connect handshake for `-u`
///   4. send TEST_START, then TEST_RUNNING
///   5. count bytes until TEST_END, then freeze the post-warm-up counters
///   6. EXCHANGE_RESULTS: read client results JSON, then send our own
///   7. DISPLAY_RESULTS, wait for IPERF_DONE

///|
/// Per-stream receiver accounting collected from the data tasks.
priv struct TestStats {
  streams : Map[Int32, @stats.TransferCounter]
  udp : @stats.UdpReceiver
  done : Map[Int32, Bool]
  mut frozen : Bool
}

///|
fn TestStats::new() -> TestStats {
  {
    streams: Map([]),
    udp: @stats.UdpReceiver::new(),
    done: Map([]),
    frozen: false,
  }
}

///|
/// Validate parameters received from an untrusted client. Returns true when
/// the parameters are unsafe and the test should be rejected with SERVER_ERROR.
///
/// Checks:
/// - `parallel` in [1, 128]: an uncapped value lets a malicious client force
///   the server to accept millions of TCP data connections (resource exhaustion).
/// - `omit` in [0, 86400] and `time` in [0, 86400]: caps prevent
///   `total_seconds = omit + time` from overflowing Int32 and producing a
///   bogus (past) deadline that ends the test instantly, or a far-future
///   deadline that hangs the server thread.
fn validate_client_params(params : @ctl.Params) -> Bool {
  let max_parallel : Int32 = 128
  let max_seconds : Int32 = 86400
  if params.udp && params.udp_counters_64bit > 0 &&
    params.blocksize() < @ctl.DATAGRAM_HEADER_SIZE_64 {
    return true
  }
  if params.parallel < 1 || params.parallel > max_parallel {
    return true
  }
  if params.omit < 0 || params.omit > max_seconds {
    return true
  }
  // time == 0 is valid for -n/-k mode (no time cap); only reject negatives
  // and absurdly large values.
  if params.time < 0 || params.time > max_seconds {
    return true
  }
  // Defense-in-depth: even with individual caps, ensure the sum fits Int32.
  if params.omit > 0 && params.time > 0 {
    if params.omit > 2147483647 - params.time {
      return true
    }
  }
  false
}

///|
fn TestStats::all_done(self : TestStats, nstreams : Int32) -> Bool {
  if self.done.length() < nstreams {
    return false
  }
  // Wait for EOF on every stream before freezing TCP receive counters.
  let mut count = 0
  for id in self.done.keys() {
    match self.done.get(id) {
      Some(true) => count += 1
      _ => ()
    }
  }
  count >= nstreams
}

///|
/// Messages flowing from data-socket tasks into the control task.
priv enum SMsg {
  Ready(@socket.Tcp)
  UdpReady(@socket.Addr)
}

///|
/// Serve tests until stopped, or exit after one completed test in one-off mode.
pub async fn run_server(port : Int32, one_off? : Bool = false) -> Int32 {
  let addr = match
    (Some(@socket.Addr::parse("0.0.0.0:\{port}")) catch { _ => None }) {
    Some(a) => a
    None => {
      println("mooniperf: invalid port \{port}")
      return 2
    }
  }
  let listener = @socket.TcpServer(addr, reuse_addr=true)
  defer listener.close()
  let udp = @socket.UdpServer(addr)
  defer udp.close()
  println("-----------------------------------------------------------")
  println("Server listening on \{port} (iperf3-compatible)")
  println("-----------------------------------------------------------")
  while true {
    let (conn, peer) = listener.accept()
    let completed = handle_test(conn, peer, listener, udp)
    if one_off && completed {
      break
    }
  }
  0
}

///|
/// Drive one full test on a freshly accepted control connection.
async fn handle_test(
  conn : @socket.Tcp,
  peer : @socket.Addr,
  listener : @socket.TcpServer,
  udp : @socket.UdpServer,
) -> Bool {
  defer conn.close()
  let streams : Array[@socket.Tcp] = []
  defer {
    for stream in streams {
      stream.close()
    }
  }
  println("Accepted connection from \{peer.to_string()}")
  let cookie = match @wire.read_cookie(conn) {
    Some(c) => c
    None => {
      return false
    }
  }
  @wire.write_state(conn, @ctl.PARAM_EXCHANGE)
  let params_json = match @wire.read_json_msg(conn) {
    Some(j) => j
    None => {
      // The peer hung up or sent a truncated payload during the parameter
      // exchange. Report it the way iperf3 does — SERVER_ERROR followed by
      // (i_errno=IERECVPARAMS, errno) — instead of closing silently, so a
      // protocol-aware client can print a real message.
      @wire.write_state(conn, @ctl.SERVER_ERROR)
      conn.write(@ctl.encode_server_error_body(114, 0))
      return false
    }
  }
  let params = @ctl.Params::from_json(params_json)
  // Validate untrusted client parameters: a malicious or buggy peer could
  // send extreme values that exhaust server resources (huge parallel),
  // overflow Int32 in total_seconds (omit + time), or run the test for an
  // unreasonable duration. Reject with SERVER_ERROR like iperf3 does for
  // bad parameters (i_errno=IERECVPARAMS=114).
  let param_err = validate_client_params(params)
  if param_err {
    @wire.write_state(conn, @ctl.SERVER_ERROR)
    conn.write(@ctl.encode_server_error_body(114, 0))
    return false
  }
  let blksize = params.blocksize()
  // v0.1 measures UDP with a single stream (one handshake, one receiver);
  // a parallel UDP test would hang waiting for extra handshakes that never
  // come, so clamp here — this also keeps real iperf3 `-u -P N` clients
  // from deadlocking the server (documented limitation, see docs/roadmap.md).
  let nstreams = if params.udp { 1 } else { params.parallel }
  let q : @aqueue.Queue[SMsg] = @aqueue.Queue(kind=@aqueue.Kind::Unbounded)
  let udp_peer = @async.with_task_group(g => {
    // --- stream acquisition ---
    if params.udp {
      g.spawn_bg(
        () => {
          let buf : FixedArray[Byte] = FixedArray::make(65536, b'\x00')
          let (n, peer2) = udp.recvfrom(buf, max_len=65536)
          if n >= 4 {
            let probe = @wire.bytes_of(buf, 4)
            if @ctl.is_udp_connect_msg(probe) {
              // Reply from the listener port; the client accepts the
              // handshake reply from any source (like iperf3).
              let _ = try {
                udp.sendto(@ctl.udp_connect_reply(), peer2)
                true
              } catch {
                _ => false
              }
              q.put(SMsg::UdpReady(peer2))
            }
          }
        },
        no_wait=true,
      )
    } else {
      // Accept the data connections sequentially in ONE task. Concurrent
      // accept() calls on the same listener are not supported by the
      // async event loop (the second pending accept never wakes / can
      // panic the poller), and iperf3 itself accepts streams one by one.
      g.spawn_bg(
        () => {
          let mut i = 0
          while i < nstreams {
            let (c, _) = listener.accept()
            match @wire.read_cookie(c) {
              Some(ck) =>
                if @wire.same_bytes(ck, cookie) {
                  q.put(SMsg::Ready(c))
                } else {
                  // iperf3 answers a bad cookie with ACCESS_DENIED.
                  @wire.write_state(c, @ctl.ACCESS_DENIED)
                  c.close()
                }
              None => c.close()
            }
            i += 1
          }
        },
        no_wait=true,
      )
    }
    // CREATE_STREAMS: the client opens its data connections only after
    // receiving this state byte (iperf3 iperf_server_api.c order).
    @wire.write_state(conn, @ctl.CREATE_STREAMS)
    // Collect every stream (blocking gets).
    let mut udp_peer : @socket.Addr? = None
    let mut got = 0
    while got < nstreams {
      match q.get() {
        SMsg::Ready(c) => {
          streams.push(c)
          got += 1
        }
        SMsg::UdpReady(peer2) => {
          udp_peer = Some(peer2)
          got += 1
        }
      }
    }
    udp_peer
  })
  // --- measured phase ---
  @wire.write_state(conn, @ctl.TEST_START)
  let t0 = @async.now()
  let omit_end = t0 + params.omit.to_int64() * 1000L
  // The receiving client ends byte/block-limited reverse tests with TEST_END.
  let receive_limit = params.reverse && (params.num > 0L || params.blockcount > 0L)
  let seconds = if receive_limit { 86400 } else { params.time }
  let deadline = omit_end + seconds.to_int64() * 1000L
  let st = TestStats::new()
  for index in 0..<nstreams {
    st.streams[@ctl.stream_id(index + 1)] = @stats.TransferCounter::new(
      omit_end,
    )
  }
  @wire.write_state(conn, @ctl.TEST_RUNNING)
  let measure_result = @async.with_task_group(g => {
    if params.udp {
      if udp_peer is Some(peer2) {
        if params.reverse {
          spawn_udp_sender(
            g,
            st,
            udp,
            peer2,
            params.bitrate(),
            t0,
            deadline,
            blksize,
            params.udp_counters_64bit > 0,
          )
        } else {
          spawn_udp_receiver(
            g,
            st,
            udp,
            blksize,
            params.udp_counters_64bit > 0,
            omit_end,
          )
        }
      }
    } else {
      let pattern = if params.reverse { @ctl.make_payload(blksize) } else { b"" }
      for index in 0..<streams.length() {
        let id = @ctl.stream_id(index + 1)
        let c = streams[index]
        if params.reverse {
          spawn_tcp_sender(g, st, c, id, deadline, pattern)
        } else {
          spawn_tcp_receiver(g, st, c, id, blksize)
        }
      }
    }
    // --- control loop ---
    let mut ok = true
    while true {
      match @wire.read_state(conn) {
        Some(s) =>
          if s == @ctl.TEST_END {
            break
          } else if s == @ctl.CLIENT_TERMINATE || s == @ctl.IPERF_DONE {
            ok = false
            break
          } else {
            ()
          }
        None => {
          ok = false
          break
        }
      }
    }
    if !ok {
      return None
    }
    let test_end = @async.now()
    let measured_end = if params.reverse {
      test_end.min(deadline)
    } else {
      test_end
    }
    let seconds = (measured_end - omit_end).max(0L).to_double() / 1000.0
    // Let forward TCP drain already queued data. Freeze reverse and UDP
    // counters at TEST_END so the result exchange cannot inflate throughput.
    if !params.reverse && !params.udp && test_end >= omit_end {
      let mut rounds = 0
      while rounds < 10 && !st.all_done(nstreams) {
        @async.sleep(50)
        rounds += 1
      }
    }
    st.frozen = true
    Some(seconds)
  })
  guard measure_result is Some(seconds) else { return false }
  // A reverse TCP peer may still be draining the data connection before
  // replying on the control socket. Signal EOF after joining the senders.
  if params.reverse && !params.udp {
    for stream in streams {
      stream.close()
    }
  }
  let summary = build_summary_text(params, st, seconds)
  let server_text = if params.get_server_output > 0 { summary } else { "" }
  // --- result exchange: server reads client results first, then sends
  // its own (client does send_results -> get_results) ---
  @wire.write_state(conn, @ctl.EXCHANGE_RESULTS)
  // The peer validates our result ids against ITS stream ids, so take
  // the id labels straight from the client's results JSON (in its stream
  // order) instead of assuming our own numbering; fall back to iperf3's
  // iperf_add_stream sequence when the peer sent no ids.
  let peer_ids : Array[Int32] = match @wire.read_json_msg(conn) {
    Some(j) => @ctl.Results::from_json(j).streams.map(fn(s) { s.id })
    None => []
  }
  @wire.write_json_msg(
    conn,
    build_results(params, st, seconds, peer_ids, server_text).to_json(),
  )
  @wire.write_state(conn, @ctl.DISPLAY_RESULTS)
  println(summary)
  @wire.read_state(conn) == Some(@ctl.IPERF_DONE)
}

///|
fn[T] spawn_tcp_receiver(
  g : @async.TaskGroup[T],
  st : TestStats,
  c : @socket.Tcp,
  id : Int32,
  blksize : Int32,
) -> Unit {
  g.spawn_bg(
    () => {
      let buf : FixedArray[Byte] = FixedArray::make(blksize, b'\x00')
      let counts = st.streams[id]
      while true {
        let n = c.read(buf, max_len=blksize)
        if n <= 0 || st.frozen {
          break
        }
        counts.record(@async.now(), n.to_int64(), 0L)
      }
      st.done[id] = true
    },
    no_wait=true,
  )
  ()
}

///|
fn[T] spawn_tcp_sender(
  g : @async.TaskGroup[T],
  st : TestStats,
  c : @socket.Tcp,
  id : Int32,
  deadline : Int64,
  pattern : Bytes,
) -> Unit {
  g.spawn_bg(
    () => {
      let blksize = pattern.length().to_int64()
      let counts = st.streams[id]
      while true {
        let now = @async.now()
        if now >= deadline || st.frozen {
          break
        }
        c.write(pattern)
        if st.frozen {
          break
        }
        counts.record(now, blksize, 0L)
      }
      st.done[id] = true
    },
    no_wait=true,
  )
  ()
}

///|
fn[T] spawn_udp_receiver(
  g : @async.TaskGroup[T],
  st : TestStats,
  udp : @socket.UdpServer,
  blksize : Int32,
  counters64 : Bool,
  omit_end : Int64,
) -> Unit {
  g.spawn_bg(
    () => {
      let rcv = st.udp
      let counts = st.streams[1]
      let buf : FixedArray[Byte] = FixedArray::make(blksize, b'\x00')
      while true {
        let (n, from) = udp.recvfrom(buf, max_len=blksize)
        let now = @async.now()
        if n <= 0 || st.frozen {
          break
        }
        if @ctl.is_udp_connect_buffer(buf, n) {
          // A reference client may announce additional UDP streams on this port.
          udp.sendto(@ctl.udp_connect_reply(), from) catch {
            _ => ()
          }
        } else {
          match @ctl.decode_datagram_buffer(buf, n, counters64) {
            Some((sec, usec, pcount)) => {
              let sent_ms = sec.to_int64() * 1000L + (usec / 1000).to_int64()
              let transit = (now - sent_ms).to_double() / 1000.0
              rcv.set_omitting(now < omit_end)
              rcv.on_datagram(pcount, transit, n)
              counts.record(now, n.to_int64(), 1L)
            }
            None => ()
          }
        }
      }
    },
    no_wait=true,
  )
  ()
}

///|
fn[T] spawn_udp_sender(
  g : @async.TaskGroup[T],
  st : TestStats,
  udp : @socket.UdpServer,
  peer : @socket.Addr,
  bitrate : Int64,
  t0 : Int64,
  deadline : Int64,
  blksize : Int32,
  counters64 : Bool,
) -> Unit {
  g.spawn_bg(
    () => {
      let buf : FixedArray[Byte] = FixedArray::make(blksize, b'x')
      let counts = st.streams[1]
      let mut sequence = 0L
      let interval = @stats.pacing_interval_ms(bitrate, blksize)
      while !st.frozen && @async.now() < deadline {
        let now = @async.now()
        let (elapsed, sent, phase_end) = counts.pacing_window(t0, now, deadline)
        let mut batch = @stats.target_datagrams(elapsed, bitrate, blksize) - sent
        if batch <= 0L {
          @async.sleep(@stats.pacing_wait_ms(elapsed, sent, interval, phase_end - now))
          continue
        }
        while batch > 0L {
          let now = @async.now()
          if now >= phase_end || st.frozen {
            break
          }
          @ctl.stamp_datagram(buf, now, sequence + 1L, counters64~)
          let ok = try {
            udp.sendto(Bytes::from_array(buf), peer)
            true
          } catch {
            _ => false
          }
          if !ok || st.frozen {
            break
          }
          sequence += 1L
          batch -= 1L
          counts.record(now, blksize.to_int64(), 1L)
        }
        @async.sleep(1)
      }
    },
    no_wait=true,
  )
  ()
}

///|
/// Build the server-side (receiver) results for EXCHANGE_RESULTS. `peer_ids`
/// carries the stream ids as the CLIENT declared them (positional match with
/// our receiver ordinals, which sort ascending as 1, 3, 4, ...); entries past
/// its length fall back to iperf3's own id sequence. `server_output_text` is
/// the summary to ride along when the client asked for --get-server-output
/// ("" keeps the JSON key absent, like iperf3).
fn build_results(
  params : @ctl.Params,
  st : TestStats,
  seconds : Double,
  peer_ids : Array[Int32],
  server_output_text : String,
) -> @ctl.Results {
  let ordinals = Array::from_iter(st.streams.keys())
  ordinals.sort()
  let streams : Array[@ctl.StreamResult] = []
  let mut pos = 0
  for id in ordinals {
    let ordinal = pos + 1
    let out_id = if pos < peer_ids.length() {
      peer_ids[pos]
    } else {
      @ctl.stream_id(ordinal)
    }
    pos += 1
    let counts = st.streams[id]
    streams.push({
      id: out_id,
      bytes: counts.bytes,
      retransmits: -1L,
      jitter: if params.udp && !params.reverse && counts.packets > 0L {
        st.udp.jitter_ms()
      } else {
        0.0
      },
      errors: if params.udp && !params.reverse {
        st.udp.cnt_error
      } else {
        -1L
      },
      omitted_errors: 0L,
      packets: if params.udp {
        counts.packets
      } else {
        -1L
      },
      omitted_packets: 0L,
      start_time: 0.0,
      end_time: seconds,
    })
  }
  if streams.is_empty() {
    let fallback = if peer_ids.length() > 0 { peer_ids[0] } else { 1 }
    streams.push({
      id: fallback,
      bytes: 0L,
      retransmits: -1L,
      jitter: 0.0,
      errors: -1L,
      omitted_errors: 0L,
      packets: -1L,
      omitted_packets: 0L,
      start_time: 0.0,
      end_time: seconds,
    })
  }
  {
    cpu_util_total: 0.0,
    cpu_util_user: 0.0,
    cpu_util_system: 0.0,
    sender_has_retransmits: 0L,
    streams,
    server_output_text,
  }
}

///|
/// iperf3-style final summary on the server console. Also returned as
/// `server_output_text` in the results JSON when the client asked for it.
fn build_summary_text(
  params : @ctl.Params,
  st : TestStats,
  seconds : Double,
) -> String {
  let out = StringBuilder()
  out.write_string(
    "- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -\n",
  )
  out.write_string("[ ID] Interval           Transfer     Bitrate\n")
  for id, counts in st.streams {
    let bps = @stats.bits_per_second(counts.bytes, seconds)
    let sb = StringBuilder()
    sb.write_string(@report.interval_prefix(id, 0.0, seconds))
    sb.write_string(@report.pad_right(@report.fmt_bytes(counts.bytes), 13))
    sb.write_string(@report.fmt_bps(bps))
    if params.udp && !params.reverse {
      sb.write_string("  \{@report.fixed(st.udp.jitter_ms(), 3)} ms")
      sb.write_string("  \{st.udp.cnt_error}/\{counts.packets}")
    }
    sb.write_string(if params.reverse { "    sender" } else { "    receiver" })
    out.write_string(sb.to_string())
    out.write_string("\n")
  }
  out.write_string("\n")
  out.to_string()
}
