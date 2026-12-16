///|
/// Whitebox tests for the server-side omit warm-up fix.
///
/// The summary must report only bytes/packets transferred during the measured
/// (post-omit) window. TestStats captures a per-stream baseline at the end of
/// the -O warm-up; the helpers subtract it from the final cumulative total.

///|
test "stats_bytes_after_omit: final cumulative minus warm-up baseline" {
  let st = TestStats::new()
  st.bytes[1] = 1000000L
  st.omit_base_bytes[1] = 150000L
  // 1000000 - 150000 = 850000 bytes in the measured window.
  assert_eq(stats_bytes_after_omit(st, 1), 850000L)
  // A stream with no captured baseline (omit=0 or unseen) reports the full
  // total — the subtraction is a no-op.
  st.bytes[3] = 500000L
  assert_eq(stats_bytes_after_omit(st, 3), 500000L)
}

///|
test "stats_packets_after_omit: final cumulative minus warm-up baseline" {
  let st = TestStats::new()
  st.packets[1] = 100L
  st.omit_base_packets[1] = 15L
  assert_eq(stats_packets_after_omit(st, 1), 85L)
  // No baseline -> full total.
  st.packets[3] = 42L
  assert_eq(stats_packets_after_omit(st, 3), 42L)
}

///|
test "stats_*_after_omit: empty TestStats (no data) yields zero" {
  let st = TestStats::new()
  assert_eq(stats_bytes_after_omit(st, 1), 0L)
  assert_eq(stats_packets_after_omit(st, 1), 0L)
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
