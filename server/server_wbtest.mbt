///|
test "results exchange excludes all warm-up bytes and packets" {
  let st = TestStats::new()
  let counts = @stats.TransferCounter::new(2000L)
  counts.record(1000L, 900L, 9L)
  counts.record(1999L, 100L, 1L)
  st.streams[1] = counts
  let p = @ctl.Params::default_params()
  p.udp = true
  p.omit = 1
  let warmup_only = build_results(p, st, 0.0, [], "").streams[0]
  assert_eq(warmup_only.bytes, 0L)
  assert_eq(warmup_only.packets, 0L)
  counts.record(2000L, 300L, 3L)
  let measured = build_results(p, st, 1.0, [], "").streams[0]
  assert_eq(measured.bytes, 300L)
  assert_eq(measured.packets, 3L)
  assert_eq(measured.start_time, 0.0)
  assert_eq(measured.end_time, 1.0)
}

///|
/// Regression for server-side parameter validation: the server receives
/// PARAM_EXCHANGE from an untrusted client and must reject extreme values
/// that could exhaust resources (huge parallel) or overflow Int32 in
/// total_seconds (omit + time). validate_client_params returns true when
/// the params are unsafe.
test "validate_client_params: rejects extreme parallel" {
  let p = @ctl.Params::default_params()
  // Default (parallel=1, omit=0, time=10) is safe.
  assert_false(validate_client_params(p))
  // parallel=0 is invalid.
  p.parallel = 0
  assert_true(validate_client_params(p))
  // parallel=129 exceeds the cap of 128.
  p.parallel = 129
  assert_true(validate_client_params(p))
  // parallel=128 is the allowed maximum.
  p.parallel = 128
  assert_false(validate_client_params(p))
}

///|
test "validate_client_params: rejects negative/extreme omit and time" {
  let p = @ctl.Params::default_params()
  // Negative omit.
  p.omit = -1
  assert_true(validate_client_params(p))
  // Omit beyond 86400.
  p.omit = 86401
  assert_true(validate_client_params(p))
  // Valid omit at the boundary.
  p.omit = 86400
  p.time = 0 // -n/-k mode; time=0 is valid
  assert_false(validate_client_params(p))
  // Negative time.
  p.omit = 0
  p.time = -1
  assert_true(validate_client_params(p))
  // Time beyond 86400.
  p.time = 86401
  assert_true(validate_client_params(p))
}

///|
test "validate_client_params: rejects omit+time overflow" {
  let p = @ctl.Params::default_params()
  // Each within individual caps but sum overflows Int32 — the individual
  // caps (86400) already prevent this, but the defense-in-depth check
  // catches any future cap relaxation. Use values near Int32 max to
  // simulate an uncapped malicious payload.
  p.omit = 2000000000
  p.time = 2000000000
  assert_true(validate_client_params(p))
}

///|
/// Regression for all_done value check: the old implementation only checked
/// done.length() >= nstreams, so a stream that sent Prog (done[id]=false)
/// but not yet Done was counted as complete. The fix checks that every
/// done[id] is actually true.
test "all_done: returns false when any stream has done[id]=false" {
  let st = TestStats::new()
  // Two streams, both sent Prog but neither sent Done yet.
  st.done[1] = false
  st.done[3] = false
  // Old bug: length()=2 >= 2 → true (wrong!). Fix: checks values → false.
  assert_false(st.all_done(2))
}

///|
test "all_done: returns true only when all streams sent Done" {
  let st = TestStats::new()
  st.done[1] = true
  st.done[3] = false
  // One done, one not — should be false.
  assert_false(st.all_done(2))
  // Now both done.
  st.done[3] = true
  assert_true(st.all_done(2))
}

///|
test "all_done: returns false when fewer streams than expected" {
  let st = TestStats::new()
  st.done[1] = true
  // Only 1 stream done but 4 expected.
  assert_false(st.all_done(4))
}

///|
async test "reverse TCP peer can drain data before exchanging results" {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let addr = listener.addr
  let udp = @socket.UdpServer(addr)
  defer udp.close()
  @async.with_timeout(6000, () => {
    @async.with_task_group(g => {
      g.spawn_bg(() => {
        let (conn, peer) = listener.accept()
        assert_true(handle_test(conn, peer, listener, udp))
      })
      let ctrl = @socket.Tcp::connect(addr)
      defer ctrl.close()
      let cookie = @ctl.new_cookie()
      @wire.write_cookie(ctrl, cookie)
      assert_eq(@wire.read_state(ctrl), Some(@ctl.PARAM_EXCHANGE))
      let params = @ctl.Params::default_params()
      params.reverse = true
      params.time = 1
      @wire.write_json_msg(ctrl, params.to_json())
      assert_eq(@wire.read_state(ctrl), Some(@ctl.CREATE_STREAMS))
      let data = @socket.Tcp::connect(addr)
      defer data.close()
      @wire.write_cookie(data, cookie)
      assert_eq(@wire.read_state(ctrl), Some(@ctl.TEST_START))
      assert_eq(@wire.read_state(ctrl), Some(@ctl.TEST_RUNNING))
      let buf : FixedArray[Byte] = FixedArray::make(65536, b'\x00')
      assert_true(data.read(buf) > 0)
      @wire.write_state(ctrl, @ctl.TEST_END)
      // Some iperf3 peers still have a blocking read on this stream.
      while data.read(buf) > 0 {
        ()
      }
      assert_eq(@wire.read_state(ctrl), Some(@ctl.EXCHANGE_RESULTS))
      @wire.write_json_msg(ctrl, @ctl.jobj([]))
      assert_true(@wire.read_json_msg(ctrl) is Some(_))
      assert_eq(@wire.read_state(ctrl), Some(@ctl.DISPLAY_RESULTS))
      @wire.write_state(ctrl, @ctl.IPERF_DONE)
    })
  })
}
