import { dlopen } from "bun:ffi"
import { signatures } from "./signatures"
import { existsSync } from "node:fs"
if (process.platform !== "linux" || process.arch !== "x64")
  throw Error("Zicomm requires Bun 1.5 on Linux x64 with glibc")
const here = import.meta.dir
export const dir =
  process.env.ZICOMM_BUN_DIR ||
  (existsSync(here + "/build.sh") ? here + "/../zig-out/" : here + "/")
function load() {
  const path = process.env.ZICOMM_LIB || dir + "lib/libzicomm.so.1"
  try {
    return dlopen(path, signatures).symbols
  } catch (cause) {
    throw Error(
      "Cannot load " +
        path +
        ". Run bun run build from bun/ or reinstall the Linux x64 package. Compiled apps need ZICOMM_BUN_DIR pointing to the directory containing lib/.",
      { cause },
    )
  }
}
export const abi = load()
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
export function size(b: Uint8Array, max = 65536): number {
  valid(b instanceof Uint8Array)
  const ab = backing.call(b),
    n = length.call(b)
  valid(ab instanceof ArrayBuffer && !ab.detached && n <= max)
  return n
}
export function idOK(id: number) {
  valid(Number.isInteger(id) && id > 0 && id <= 0xffffffff)
}
