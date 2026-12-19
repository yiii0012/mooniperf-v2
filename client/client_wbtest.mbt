///|
/// Boundary tests for client-side helpers (private to this package).
test "split_limit: totals are split per stream, at least 1 each" {
  assert_eq(split_limit(0L, 4), 0L)
  assert_eq(split_limit(10L, 4), 2L)
  assert_eq(split_limit(2L, 4), 1L)
  assert_eq(split_limit(1L, 1), 1L)
  // Stream count below 1 is clamped instead of dividing by zero.
  assert_eq(split_limit(10L, 0), 10L)
}

///|
test "stream_block_limit rounds shares without changing the total" {
  assert_eq(stream_block_limit(5L, 2, 0), Some(3L))
  assert_eq(stream_block_limit(5L, 2, 1), Some(2L))
  assert_eq(stream_block_limit(1L, 3, 0), Some(1L))
  assert_eq(stream_block_limit(1L, 3, 1), Some(0L))
  assert_eq(stream_block_limit(0L, 3, 1), None)
}

///|
test "effective_blksize: explicit -l wins, else protocol default" {
  let base : ClientConfig = {
    host: "",
    port: 5201,
    time: 10,
    omit: 0,
    interval: 1.0,
    parallel: 1,
    reverse: false,
    udp: false,
    bandwidth: 0L,
    blksize: 0,
    num_bytes: 0L,
    blockcount: 0L,
    window: 0,
    get_server_output: false,
    json: false,
  }
  assert_eq(effective_blksize(base), 131072)
  assert_eq(effective_blksize({ ..base, udp: true, }), 8192)
  assert_eq(effective_blksize({ ..base, blksize: 65536, }), 65536)
  assert_eq(effective_blksize({ ..base, udp: true, blksize: 4096, }), 4096)
}

///|
test "send_bitrate: -1 falls back to iperf3 defaults, 0 is unlimited" {
  // Option not given (-1): UDP defaults to iperf3's UDP_RATE (1024 * 1024),
  // TCP unlimited.
  assert_eq(send_bitrate(-1L, true), 1048576L)
  assert_eq(send_bitrate(-1L, false), 0L)
  // -b 0 explicitly means unlimited (iperf3 semantics), for both protocols.
  assert_eq(send_bitrate(0L, true), 0L)
  assert_eq(send_bitrate(0L, false), 0L)
  // A positive target paces UDP and TCP alike.
  assert_eq(send_bitrate(10000000L, true), 10000000L)
  assert_eq(send_bitrate(10000000L, false), 10000000L)
}

///|
test "reverse UDP summary uses server sent bytes and client receive stats" {
  let cfg : ClientConfig = {
    host: "127.0.0.1",
    port: 5201,
    time: 1,
    omit: 0,
    interval: 1.0,
    parallel: 1,
    reverse: true,
    udp: true,
    bandwidth: 0L,
    blksize: 100,
    num_bytes: 0L,
    blockcount: 0L,
    window: 0,
    get_server_output: false,
    json: true,
  }
  let st = CStats::new()
  st.bytes[1] = 900L
  st.packets[1] = 9L
  st.jitter[1] = 0.5
  let server = @ctl.Results::single({
    ..empty_stream(),
    id: 1,
    bytes: 1000L,
    packets: 20L,
    omitted_packets: 10L,
    end_time: 1.25,
  })
  let report = build_json_report(cfg, st, [], server, 1.0)
  guard report
    is { "end": { "sum_sent": sent, "sum_received": received, .. }, .. } else {
    fail("missing report totals")
  }
  assert_true(
    sent
    is {
      "sender": True,
      "bytes": Number(1000.0, ..),
      "seconds": Number(1.25, ..),
      ..
    },
  )
  assert_true(
    received
    is {
      "sender": False,
      "bytes": Number(900.0, ..),
      "seconds": Number(1.0, ..),
      "jitter_ms": Number(0.5, ..),
      "lost_packets": Number(1.0, ..),
      "lost_percent": Number(10.0, ..),
      ..
    },
  )
}

///|
test "stamp_datagram patches the 12-byte iperf3 UDP header in place" {
  let buf : FixedArray[Byte] = FixedArray::make(16, b'\x00')
  // 1700000000 s + 500 ms; sequence 7.
  @ctl.stamp_datagram(buf, 1700000000500L, 7L)
  assert_eq(@ctl.get_u32_be(@wire.bytes_of(buf, 12), 0), 1700000000)
  assert_eq(@ctl.get_u32_be(@wire.bytes_of(buf, 12), 4), 500000)
  assert_eq(@ctl.get_u32_be(@wire.bytes_of(buf, 12), 8), 7)
  // Milliseconds beyond the second roll over correctly.
  @ctl.stamp_datagram(buf, 1700000000999L, 1L)
  assert_eq(@ctl.get_u32_be(@wire.bytes_of(buf, 12), 0), 1700000000)
  assert_eq(@ctl.get_u32_be(@wire.bytes_of(buf, 12), 4), 999000)
}
