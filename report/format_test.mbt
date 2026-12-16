///|
/// Tests for iperf3-style formatting.
test "fixed formatting with rounding and padding" {
  assert_eq(@report.fixed(1.0, 2), "1.00")
  assert_eq(@report.fixed(9.416, 2), "9.42")
  assert_eq(@report.fixed(938.4, 1), "938.4")
  assert_eq(@report.fixed(0.05, 3), "0.050")
  assert_eq(@report.fixed(-2.5, 0), "-3")
  assert_eq(@report.fixed(0.0, 2), "0.00")
  assert_eq(@report.fixed(1234.567, 4), "1234.5670")
}

///|
test "byte humanization is 1024-based like iperf3" {
  assert_eq(@report.fmt_bytes(125000L), "122 KBytes")
  // ~1.18e9 bytes is the "1.10 GBytes" of a 10 s 945 Mbit/s run.
  assert_eq(@report.fmt_bytes(1181938688L), "1.10 GBytes")
  assert_eq(@report.fmt_bytes(999L), "999 Bytes")
  assert_eq(@report.fmt_bytes(0L), "0.00 Bytes")
}

///|
test "bitrate humanization is 1000-based like iperf3" {
  assert_eq(@report.fmt_bps(1000000.0), "1.00 Mbits/sec")
  assert_eq(@report.fmt_bps(945600000.0), "946 Mbits/sec")
  assert_eq(@report.fmt_bps(1024.0), "1.02 Kbits/sec")
  assert_eq(@report.fmt_bps(0.0), "0.00 bits/sec")
}

///|
test "column padding and interval prefix" {
  assert_eq(@report.pad_left("5", 3), "  5")
  assert_eq(@report.pad_right("sec", 6), "sec   ")
  let line = @report.interval_prefix(5, 0.0, 1.0)
  assert_true(line.contains("5"))
  assert_true(line.contains("0.00-1.00"))
  assert_true(line.contains("sec"))
}

///|
/// Regression for negative-interval clamp: when a test ends during the
/// warm-up window (end < start, e.g. the peer terminated before -O elapsed),
/// the old code printed a negative interval like "5.00-3.00 sec". The fix
/// clamps end to >= start so the displayed interval is never negative.
test "interval_prefix: clamps end to start when end < start" {
  // end (3.0) < start (5.0): old code showed "5.00-3.00", fix shows "5.00-5.00".
  let line = @report.interval_prefix(1, 5.0, 3.0)
  assert_true(line.contains("5.00-5.00"))
  assert_false(line.contains("5.00-3.00"))
  // Normal case (end > start) is unchanged.
  let normal = @report.interval_prefix(1, 0.0, 10.0)
  assert_true(normal.contains("0.00-10.00"))
  // Edge case: end == start (zero-duration interval) is fine.
  let zero = @report.interval_prefix(1, 2.0, 2.0)
  assert_true(zero.contains("2.00-2.00"))
}
