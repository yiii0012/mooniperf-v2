/// Final summary (human text) and the iperf3-compatible `-J` JSON @report.

///|
/// Human-readable final summary, iperf3 layout.
fn print_final(
  cfg : ClientConfig,
  st : CStats,
  server : @ctl.Results,
  t0 : Int64,
  end_t : Int64,
  omit_base : OmitBase,
) -> Unit {
  let elapsed = (end_t - t0).to_double() / 1000.0
  // Clamp the measured window to >= 0: if the test ended during the warm-up
  // phase (elapsed < omit), the raw difference is negative and would produce
  // misleading bitrate/interval output. bits_per_second already guards
  // against <= 0, but the interval_prefix start/end pair still needs a
  // non-negative window for correct display.
  let window = if elapsed > cfg.omit.to_double() {
    elapsed - cfg.omit.to_double()
  } else {
    0.0
  }
  println("- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -")
  if cfg.udp {
    println(
      "[ ID] Interval           Transfer     Bitrate         Jitter    Lost/Total  Lost%",
    )
    for id in st.bytes.keys() {
      // Post-omit bytes: cumulative total minus the warm-up baseline.
      let bytes = mget64(st.bytes, id, 0L) - omit_base.bytes_of(id)
      let pkts = mget64(st.packets, id, 0L) - omit_base.packets_of(id)
      let bps = @stats.bits_per_second(bytes, window)
      let sb = StringBuilder()
      sb.write_string(
        @report.interval_prefix(id, cfg.omit.to_double(), elapsed),
      )
      sb.write_string(@report.pad_right(@report.fmt_bytes(bytes), 13))
      sb.write_string(@report.fmt_bps(bps))
      if cfg.reverse {
        let sent_pkts = if server.streams.length() > 0 {
          server.streams[0].packets
        } else {
          pkts
        }
        let jitter = mgetd(st.jitter, id, 0.0)
        sb.write_string(udp_receiver_summary(jitter, sent_pkts, pkts))
      } else {
        sb.write_string("  0.000 ms  0/\{pkts} (0.00%)    sender")
      }
      println(sb.to_string())
    }
    for s in server.streams {
      let window_s = s.end_time - s.start_time
      let bps = @stats.bits_per_second(s.bytes, window_s)
      let sb = StringBuilder()
      sb.write_string(@report.interval_prefix(s.id, s.start_time, s.end_time))
      sb.write_string(@report.pad_right(@report.fmt_bytes(s.bytes), 13))
      sb.write_string(@report.fmt_bps(bps))
      if cfg.reverse {
        sb.write_string("  0.000 ms  0/\{s.packets} (0.00%)    sender")
      } else {
        let sent_pkts = total_packets(st) - total_omit_packets(omit_base)
        sb.write_string(udp_receiver_summary(s.jitter, sent_pkts, s.packets))
      }
      println(sb.to_string())
    }
  } else {
    println("[ ID] Interval           Transfer     Bitrate         Retr")
    for id in st.bytes.keys() {
      // Post-omit bytes: cumulative total minus the warm-up baseline.
      let bytes = mget64(st.bytes, id, 0L) - omit_base.bytes_of(id)
      let bps = @stats.bits_per_second(bytes, window)
      let sb = StringBuilder()
      sb.write_string(
        @report.interval_prefix(id, cfg.omit.to_double(), elapsed),
      )
      sb.write_string(@report.pad_right(@report.fmt_bytes(bytes), 13))
      sb.write_string(@report.fmt_bps(bps))
      if cfg.reverse {
        sb.write_string("                  receiver")
      } else {
        sb.write_string(@report.pad_left("0", 8))
        sb.write_string("             sender")
      }
      println(sb.to_string())
    }
    for s in server.streams {
      let window_s = s.end_time - s.start_time
      let bps = @stats.bits_per_second(s.bytes, window_s)
      let sb = StringBuilder()
      sb.write_string(@report.interval_prefix(s.id, s.start_time, s.end_time))
      sb.write_string(@report.pad_right(@report.fmt_bytes(s.bytes), 13))
      sb.write_string(@report.fmt_bps(bps))
      if cfg.reverse {
        sb.write_string(@report.pad_left("0", 8))
        sb.write_string("             sender")
      } else {
        sb.write_string("                  receiver")
      }
      println(sb.to_string())
    }
  }
  println("")
  println("iperf Done.")
  ()
}

///|
fn udp_receiver_summary(
  jitter : Double,
  sent : Int64,
  received : Int64,
) -> String {
  let lost = (sent - received).max(0L)
  let pct = if sent > 0L {
    lost.to_double() / sent.to_double() * 100.0
  } else {
    0.0
  }
  "  \{@report.fixed(jitter, 3)} ms  \{lost}/\{sent} (\{@report.fixed(pct, 2)}%)    receiver"
}

///|
fn jnum(v : Double) -> @json.Json {
  @ctl.jnum(v)
}

///|
fn jnum64(v : Int64) -> @json.Json {
  @ctl.jnum64(v)
}

///|
fn jstr(v : String) -> @json.Json {
  @ctl.jstr(v)
}

///|
fn jbool(v : Bool) -> @json.Json {
  @ctl.jbool(v)
}

///|
fn pair(k : String, v : @json.Json) -> (String, @json.Json) {
  (k, v)
}

///|
fn obj(fields : Array[(String, @json.Json)]) -> @json.Json {
  @ctl.jobj(fields)
}

///|
/// Build a stream/sum entry with the TCP- or UDP-specific tail fields.
fn stream_entry(
  socket : Int32,
  start : Double,
  end : Double,
  bytes : Int64,
  sender : Bool,
  udp : Bool,
  packets : Int64,
  jitter : Double,
  lost : Int64,
  retransmits : Int64,
) -> @json.Json {
  let bps = @stats.bits_per_second(bytes, end - start)
  let fields : Array[(String, @json.Json)] = [
    pair("socket", jnum(socket.to_double())),
    pair("start", jnum(start)),
    pair("end", jnum(end)),
    pair("seconds", jnum(end - start)),
    pair("bytes", jnum64(bytes)),
    pair("bits_per_second", jnum(bps)),
    pair("sender", jbool(sender)),
  ]
  if udp {
    let pct = if packets > 0L && lost >= 0L {
      lost.to_double() / packets.to_double() * 100.0
    } else {
      0.0
    }
    fields.push(pair("packets", jnum64(packets)))
    fields.push(pair("jitter_ms", jnum(jitter)))
    fields.push(pair("lost_packets", jnum64(lost)))
    fields.push(pair("lost_percent", jnum(pct)))
    fields.push(pair("out_of_order", jnum64(0L)))
  } else {
    fields.push(pair("retransmits", jnum64(retransmits)))
    fields.push(pair("max_snd_cwnd", jnum64(0L)))
    fields.push(pair("snd_wnd", jnum64(0L)))
    fields.push(pair("rtt", jnum64(0L)))
    fields.push(pair("rttvar", jnum64(0L)))
    fields.push(pair("pmtu", jnum64(0L)))
  }
  obj(fields)
}

///|
/// Interval record entry (subset of stream_entry, sender-side only).
fn interval_entry(rec : IRecord, udp : Bool, sender : Bool) -> @json.Json {
  let bps = @stats.bits_per_second(rec.bytes, rec.end - rec.start)
  let fields : Array[(String, @json.Json)] = [
    pair("socket", jnum(rec.socket.to_double())),
    pair("start", jnum(rec.start)),
    pair("end", jnum(rec.end)),
    pair("seconds", jnum(rec.end - rec.start)),
    pair("bytes", jnum64(rec.bytes)),
    pair("bits_per_second", jnum(bps)),
    pair("omitted", jbool(rec.omitted)),
    pair("sender", jbool(sender)),
  ]
  if udp {
    fields.push(pair("packets", jnum64(rec.packets)))
    fields.push(pair("jitter_ms", jnum(0.0)))
    fields.push(pair("lost_packets", jnum64(0L)))
    fields.push(pair("lost_percent", jnum(0.0)))
    fields.push(pair("out_of_order", jnum64(0L)))
  } else {
    fields.push(pair("retransmits", jnum64(-1L)))
  }
  obj(fields)
}

///|
/// Build the `-J` report, following iperf3's top-level structure:
/// start / intervals / end{streams, sum_sent, sum_received,
/// cpu_utilization_percent, congestion-control strings}.
fn build_json_report(
  cfg : ClientConfig,
  st : CStats,
  intervals : Array[IRecord],
  server : @ctl.Results,
  t0 : Int64,
  end_t : Int64,
  omit_base : OmitBase,
) -> @json.Json {
  let elapsed_raw = (end_t - t0).to_double() / 1000.0
  // Clamp elapsed to >= omit so stream_entry's (end - start) is never
  // negative (would produce negative "seconds" and a 0 bitrate in -J mode).
  let elapsed = if elapsed_raw > cfg.omit.to_double() {
    elapsed_raw
  } else {
    cfg.omit.to_double()
  }
  let recs = intervals
    .iter()
    .map(fn(rec) { interval_entry(rec, cfg.udp, !cfg.reverse) })
    .collect()
  // end.streams: client-side entries first (marked by our role), then the
  // remote side from the EXCHANGE_RESULTS payload.
  let end_streams : Array[@json.Json] = []
  for id in st.bytes.keys() {
    // Post-omit bytes/packets for the client-side stream entry.
    end_streams.push(
      stream_entry(
        id,
        cfg.omit.to_double(),
        elapsed,
        mget64(st.bytes, id, 0L) - omit_base.bytes_of(id),
        !cfg.reverse,
        cfg.udp,
        mget64(st.packets, id, 0L) - omit_base.packets_of(id),
        mgetd(st.jitter, id, 0.0),
        0L,
        -1L,
      ),
    )
  }
  let mut peer_bytes : Int64 = 0L
  let mut peer_packets : Int64 = 0L
  let mut peer_jitter : Double = 0.0
  for s in server.streams {
    end_streams.push(
      stream_entry(
        s.id,
        s.start_time,
        s.end_time,
        s.bytes,
        cfg.reverse,
        cfg.udp,
        s.packets,
        s.jitter,
        s.errors,
        s.retransmits,
      ),
    )
    peer_bytes += s.bytes
    peer_packets += s.packets
    peer_jitter = s.jitter
  }
  let local_bytes = total_bytes(st) - total_omit_bytes(omit_base)
  let local_packets = total_packets(st) - total_omit_packets(omit_base)
  let (sent_bytes, sent_packets, recv_bytes, recv_packets, recv_jitter) = if cfg.reverse {
    (
      peer_bytes,
      peer_packets,
      local_bytes,
      local_packets,
      mgetd(st.jitter, 1, 0.0),
    )
  } else {
    (local_bytes, local_packets, peer_bytes, peer_packets, peer_jitter)
  }
  let lost = (sent_packets - recv_packets).max(0L)
  let cpu = obj([
    pair("host_total", jnum(0.0)),
    pair("host_user", jnum(0.0)),
    pair("host_system", jnum(0.0)),
    pair("remote_total", jnum(0.0)),
    pair("remote_user", jnum(0.0)),
    pair("remote_system", jnum(0.0)),
  ])
  let end_obj = obj([
    pair("streams", @ctl.jarr(end_streams)),
    pair(
      "sum_sent",
      stream_entry(
        -1,
        cfg.omit.to_double(),
        elapsed,
        sent_bytes,
        true,
        cfg.udp,
        sent_packets,
        0.0,
        0L,
        -1L,
      ),
    ),
    pair(
      "sum_received",
      stream_entry(
        -1,
        cfg.omit.to_double(),
        elapsed,
        recv_bytes,
        false,
        cfg.udp,
        recv_packets + lost,
        recv_jitter,
        lost,
        -1L,
      ),
    ),
    pair("cpu_utilization_percent", cpu),
    pair("sender_tcp_congestion_control", jstr("")),
    pair("receiver_tcp_congestion_control", jstr("")),
  ])
  let start_obj = obj([
    pair("version", jstr(VERSION)),
    pair("system_info", jstr("MoonBit native")),
    pair(
      "test_start",
      obj([
        pair("protocol", jstr(if cfg.udp { "UDP" } else { "TCP" })),
        pair("num_streams", jnum(cfg.parallel.to_double())),
        pair("blksize", jnum(effective_blksize(cfg).to_double())),
        pair("omit", jnum(cfg.omit.to_double())),
        pair("duration", jnum(cfg.time.to_double())),
        pair("bytes", jnum64(cfg.num_bytes)),
        pair("blockcount", jnum64(cfg.blockcount)),
        pair("send_window", jnum(cfg.window.to_double())),
        pair("parallel", jnum(cfg.parallel.to_double())),
        pair("reverse", jnum(if cfg.reverse { 1.0 } else { 0.0 })),
        pair("udp", jbool(cfg.udp)),
      ]),
    ),
  ])
  let fields : Array[(String, @json.Json)] = [
    pair("start", start_obj),
    pair("intervals", @ctl.jarr(recs)),
    pair("end", end_obj),
  ]
  // --get-server-output: embed the server's summary in the report, like
  // iperf3 does with server_output_json (we surface the same text).
  if server.server_output_text != "" {
    fields.push(pair("server_output_text", jstr(server.server_output_text)))
  }
  obj(fields)
}
