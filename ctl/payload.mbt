/// Shared payload helpers used by both the client and server data tasks.
/// Extracted from client/client.mbt and server/server.mbt to eliminate the
/// duplicated definitions.

///|
/// The iperf3 payload: a block filled with 'x' (0x78), built once per test.
pub fn make_payload(blksize : Int32) -> Bytes {
  Bytes::from_array(FixedArray::make(blksize, b'x'))
}

///|
/// Patch the negotiated iperf3 UDP header into a send buffer.
pub fn stamp_datagram(
  buf : FixedArray[Byte],
  now_ms : Int64,
  pcount : Int64,
  counters64? : Bool = false,
) -> Unit {
  let sec = (now_ms / 1000L).to_int()
  let usec = (now_ms % 1000L * 1000L).to_int()
  put_u32_be(buf, 0, sec)
  put_u32_be(buf, 4, usec)
  if counters64 {
    put_u64_be(buf, 8, pcount)
  } else {
    put_u32_be(buf, 8, pcount.to_int())
  }
  ()
}
