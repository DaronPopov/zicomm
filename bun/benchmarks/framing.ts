export function tsEncode(id: number, seq: bigint, p: Uint8Array) {
  if (
    !Number.isInteger(id) ||
    id < 1 ||
    id > 0xffffffff ||
    seq < 0n ||
    seq > 0xffffffffffffffffn ||
    p.length > 65536
  )
    throw RangeError()
  const w = new Uint8Array(24 + p.length),
    d = new DataView(w.buffer)
  d.setUint32(0, 0x5a434f4d)
  d.setUint16(4, 1)
  d.setUint8(6, 2)
  d.setUint32(8, id)
  d.setBigUint64(12, seq)
  d.setUint32(20, p.length)
  w.set(p, 24)
  return w
}
export function tsDecode(w: Uint8Array) {
  const d = new DataView(w.buffer, w.byteOffset, w.length)
  if (
    w.length < 24 ||
    w.length > 65560 ||
    d.getUint32(0) !== 0x5a434f4d ||
    d.getUint16(4) !== 1 ||
    d.getUint8(6) < 1 ||
    d.getUint8(6) > 3 ||
    d.getUint8(7) ||
    !d.getUint32(8) ||
    d.getUint32(20) !== w.length - 24
  )
    throw Error()
  return { seq: d.getBigUint64(12), id: d.getUint32(8), kind: d.getUint8(6), payload: w.subarray(24) }
}
