/// Shared payload helpers used by both the client and server data tasks.
/// Extracted from client/client.mbt and server/server.mbt to eliminate the
/// duplicated definitions.

///|
/// The iperf3 payload: a block filled with 'x' (0x78), built once per test.
pub fn make_payload(blksize : Int32) -> Bytes {
  Bytes::from_array(FixedArray::make(blksize, b'x'))
}

///|
/// Patch the 12-byte datagram header into a send buffer (32-bit counters).
/// `now_ms` is a millisecond timestamp; `pcount` is the datagram sequence
/// number. Both are split into the iperf3 wire format (sec, usec, pcount as
/// 32-bit big-endian words).
pub fn stamp_datagram(
  buf : FixedArray[Byte],
  now_ms : Int64,
  pcount : Int64,
) -> Unit {
  let sec = (now_ms / 1000L).to_int()
  let usec = (now_ms % 1000L * 1000L).to_int()
  put_u32_be(buf, 0, sec)
  put_u32_be(buf, 4, usec)
  put_u32_be(buf, 8, pcount.to_int())
  ()
}
