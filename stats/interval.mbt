/// Throughput interval accounting shared by client and server.

///|
/// Bitrate in bits per second for `bytes` transferred over `seconds`.
pub fn bits_per_second(bytes : Int64, seconds : Double) -> Double {
  if seconds <= 0.0 {
    return 0.0
  }
  bytes.to_double() * 8.0 / seconds
}

///|
/// Per-stream counters split at the local warm-up boundary. Keeping the two
/// windows separate makes reporting independent of when a task samples them.
pub struct TransferCounter {
  measurement_start : Int64
  mut warmup_bytes : Int64
  mut warmup_packets : Int64
  mut bytes : Int64
  mut packets : Int64
}

///|
pub fn TransferCounter::new(measurement_start : Int64) -> TransferCounter {
  {
    measurement_start,
    warmup_bytes: 0L,
    warmup_packets: 0L,
    bytes: 0L,
    packets: 0L,
  }
}

///|
pub fn TransferCounter::record(
  self : TransferCounter,
  at : Int64,
  bytes : Int64,
  packets : Int64,
) -> Unit {
  if at < self.measurement_start {
    self.warmup_bytes += bytes
    self.warmup_packets += packets
  } else {
    self.bytes += bytes
    self.packets += packets
  }
}

///|
/// Start a new pacing schedule at the measurement boundary so delayed
/// warm-up transfers cannot grant credit to the measured phase.
pub fn TransferCounter::pacing_window(
  self : TransferCounter,
  started : Int64,
  now : Int64,
  deadline : Int64,
) -> (Int64, Int64, Int64) {
  if now < self.measurement_start {
    (now - started + 1L, self.warmup_packets, self.measurement_start.min(deadline))
  } else {
    (now - self.measurement_start + 1L, self.packets, deadline)
  }
}

///|
/// A point-in-time counter snapshot (monotonic-ish clock in ms).
pub(all) struct Snapshot {
  t_ms : Int64
  bytes : Int64
  packets : Int64
}

///|
pub fn Snapshot::new(t_ms : Int64, bytes : Int64, packets : Int64) -> Snapshot {
  { t_ms, bytes, packets, }
}

///|
/// Aggregated delta between two snapshots.
pub(all) struct Delta {
  seconds : Double
  bytes : Int64
  packets : Int64
  bits_per_second : Double
}

///|
pub fn Delta::between(prev : Snapshot, cur : Snapshot) -> Delta {
  let seconds = (cur.t_ms - prev.t_ms).to_double() / 1000.0
  let bytes = cur.bytes - prev.bytes
  let packets = cur.packets - prev.packets
  { seconds, bytes, packets, bits_per_second: bits_per_second(bytes, seconds), }
}

///|
/// Total delta from test start to `cur`.
pub fn Delta::since(start : Snapshot, cur : Snapshot) -> Delta {
  Delta::between(start, cur)
}

///|
/// Number of datagrams the sender should have emitted by `elapsed_ms` for a
/// target bitrate. Used for time-driven UDP pacing that works at any rate
/// without per-packet sleeps at high speeds.
pub fn target_datagrams(
  elapsed_ms : Int64,
  bitrate : Int64,
  datagram_size : Int32,
) -> Int64 {
  if bitrate <= 0L || datagram_size <= 0 {
    return 0L
  }
  let denom = 8L * 1000L * datagram_size.to_int64()
  // elapsed_ms * bitrate / denom, in 64-bit math. The product can overflow
  // for long tests at extreme rates (e.g. days at 1 Tbit/s); detect the wrap
  // and fall back to double math, clamped to the Int64 range.
  let num = elapsed_ms * bitrate
  if elapsed_ms > 0L && num / bitrate != elapsed_ms {
    let est = elapsed_ms.to_double() * bitrate.to_double() / denom.to_double()
    let max_i64 = 9223372036854775807L
    if est >= max_i64.to_double() {
      max_i64
    } else {
      est.to_int64()
    }
  } else {
    num / denom
  }
}

///|
/// Sleep interval in milliseconds between paced datagrams (>= 1 means
/// per-datagram pacing is meaningful).
pub fn pacing_interval_ms(bitrate : Int64, datagram_size : Int32) -> Double {
  if bitrate <= 0L || datagram_size <= 0 {
    return 0.0
  }
  datagram_size.to_double() * 8.0 * 1000.0 / bitrate.to_double()
}

///|
/// Sleep until the next paced block is due, with a bounded wait so a sender
/// periodically rechecks the clock and the measurement deadline.
pub fn pacing_wait_ms(
  elapsed : Int64,
  sent : Int64,
  interval : Double,
  remaining : Int64,
) -> Int32 {
  let next = ((sent.to_double() + 1.0) * interval).ceil()
  let wait = (next - elapsed.to_double()).clamp(min=1.0, max=100.0).to_int64()
  wait.min(remaining).max(1L).to_int()
}
