import { dlopen } from "bun:ffi"
import { signatures } from "./signatures"
export const dir = process.env.ZICOMM_BUN_DIR || import.meta.dir + "/../zig-out/"
export const abi = dlopen(process.env.ZICOMM_LIB || dir + "lib/libzicomm.so", signatures).symbols
if (abi.zicomm_abi_version() !== 0x01010000) throw Error("ABI mismatch")
export function check(r: number) {
  if (r) throw Error("native status " + r)
}
export function valid(ok: boolean) {
  if (!ok) throw RangeError("invalid argument or state")
}
const proto = Object.getPrototypeOf(Uint8Array.prototype)
export const length = Object.getOwnPropertyDescriptor(proto, "length")!.get!
export const backing = Object.getOwnPropertyDescriptor(proto, "buffer")!.get!
export function size(b: Uint8Array, max = 65536) {
  valid(b instanceof Uint8Array)
  const ab = backing.call(b),
    n = length.call(b)
  valid(ab instanceof ArrayBuffer && !ab.detached && n <= max)
  return n
}
export function idOK(id: number) {
  valid(Number.isInteger(id) && id > 0 && id <= 0xffffffff)
}
