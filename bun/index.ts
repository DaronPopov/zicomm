import {dlopen, type Pointer} from "bun:ffi"
import {signatures} from "./signatures"
const lib = dlopen(process.env.ZICOMM_LIB || import.meta.dir+"/../zig-out/lib/libzicomm.so", signatures)
const z = lib.symbols
export const version = z.zicomm_abi_version
if(version()!==0x01010000) throw Error("ABI mismatch")
const c = dlopen("libc.so.6", {
 posix_memalign:{args:["ptr","usize","usize"],returns:"i32"},
 free:{args:["ptr"],returns:"void"},
 memcpy:{args:["ptr","ptr","usize"],returns:"ptr"}
}).symbols
function check(status:number){if(status) throw Error("native status "+status)}
function valid(ok:boolean){if(!ok) throw RangeError("invalid argument or state")}
function bytes(b:Uint8Array,max:number){
 valid(b instanceof Uint8Array && b.buffer instanceof ArrayBuffer && !b.buffer.detached && b.length<=max)
 return b.length?b:null
}
function idCheck(id:number){valid(Number.isInteger(id)&&id>0&&id<=0xffffffff)}
export function encode(id:number,seq:bigint,p:Uint8Array,out=new Uint8Array(24+p.length),kind=2){
 idCheck(id)
 valid(typeof seq==="bigint"&&seq>=0n&&seq<=0xffffffffffffffffn&&[1,2,3].includes(kind))
 const h=new BigUint64Array(3), d=new DataView(h.buffer)
 h[0]=seq; d.setUint32(8,id,true); d.setUint32(12,p.length,true)
 d.setUint16(16,1,true); d.setUint8(18,kind)
 const n=new BigUint64Array(1)
 check(z.zicomm_frame_encode(h,bytes(p,65536),p.length,bytes(out,Number.MAX_SAFE_INTEGER),out.length,n))
 return out.subarray(0,Number(n[0]))
}
function metadata(h:BigUint64Array){
 const d=new DataView(h.buffer)
 return {id:d.getUint32(8,true),seq:h[0],kind:d.getUint8(18)}
}
export function decode(w:Uint8Array){
 const h=new BigUint64Array(5)
 check(z.zicomm_frame_decode(bytes(w,65560),w.length,h))
 return {...metadata(h),payload:w.subarray(24)}
}
function copy(addr:bigint,len:bigint){
 const b=new Uint8Array(Number(len))
 if(len)c.memcpy(b,Number(addr) as Pointer,len)
 return b
}
let lifetime=0n
export class Session {
 #storage:Pointer[]=[]
 #s!:Pointer
 #i!:Pointer
 #o!:Pointer
 #keys=new Map<number,BigUint64Array>()
 #sending=false
 #accepted=false
 #pending=false
 #alloc([size,alignment]:BigUint64Array){
  const p=new BigUint64Array(1)
  check(c.posix_memalign(p,alignment<8n?8n:alignment,size))
  const addr=Number(p[0]) as Pointer
  this.#storage.push(addr)
  valid(p[0]%alignment===0n)
  return addr
 }
 constructor(slots:number){
  valid(Number.isInteger(slots)&&slots>=1&&slots<=128)
  const r=new BigUint64Array(2),p=new BigUint64Array(1)
  try{
   check(z.zicomm_session_requirements(slots,r))
   check(z.zicomm_session_init(this.#alloc(r),r[0],slots,++lifetime,p))
   this.#s=Number(p[0]) as Pointer
   check(z.zicomm_ingress_requirements(r))
   check(z.zicomm_ingress_init(this.#s,this.#alloc(r),r[0],this.#alloc(new BigUint64Array([65536n,8n])),65536,p))
   this.#i=Number(p[0]) as Pointer
   check(z.zicomm_egress_requirements(r))
   check(z.zicomm_egress_init(this.#s,this.#alloc(r),r[0],this.#alloc(new BigUint64Array([65560n,8n])),65560,p))
   this.#o=Number(p[0]) as Pointer
  }catch(e){this.#free();throw e}
 }
 #free(){for(const p of this.#storage)c.free(p);this.#storage=[]}
 #live(){valid(this.#storage.length>0)}
 open(id:number){
  this.#live();idCheck(id)
  const k=new BigUint64Array(4)
  check(z.zicomm_stream_open(this.#s,id,k));this.#keys.set(id,k)
 }
 retire(id:number){
  this.#live();valid(!this.#sending&&!this.#pending&&!this.#accepted)
  const k=this.#keys.get(id)!
  valid(!!k)
  const info=new Uint32Array(2)
  check(z.zicomm_stream_lookup(this.#s,k,info))
  if(info[1]===0)check(z.zicomm_stream_begin_close(this.#s,k))
  if(info[1]<=1)check(z.zicomm_stream_finish_close(this.#s,k))
  check(z.zicomm_stream_retire(this.#s,k));this.#keys.delete(id)
  valid(z.zicomm_stream_lookup(this.#s,k,info)===4)
 }
 commit(id:number,p:Uint8Array){
  this.#live()
  const k=this.#keys.get(id)!,out=new BigUint64Array(3)
  valid(!!k&&!this.#sending)
  check(z.zicomm_egress_prepare(this.#o,k,2,0,bytes(p,65536),p.length))
  const status=z.zicomm_egress_commit(this.#o,out)
  if(status){check(z.zicomm_egress_cancel(this.#o));check(status)}
  this.#sending=true
  return {seq:out[0],wire:copy(out[1],out[2])}
 }
 sent(){this.#live();check(z.zicomm_egress_settle(this.#o));this.#sending=false}
 feed(b:Uint8Array){
  this.#live();valid(!this.#accepted&&!this.#pending)
  const n=new BigUint64Array(1),event=new Uint32Array(1)
  check(z.zicomm_ingress_feed(this.#i,bytes(b,65560),b.length,n,event))
  this.#pending=event[0]===1
  return {used:Number(n[0]),pending:this.#pending}
 }
 accept(){
  this.#live()
  const h=new BigUint64Array(5)
  const status=z.zicomm_ingress_accept(this.#i,h)
  if(status){
   const state=new Uint32Array(1)
   check(z.zicomm_ingress_state(this.#i,state,new Int32Array(1)))
   this.#pending=state[0]===1
   check(status)
  }
  this.#pending=false;this.#accepted=true
  return {...metadata(h),payload:copy(h[3],h[4])}
 }
 settle(){this.#live();check(z.zicomm_ingress_settle(this.#i));this.#accepted=false}
 finish(){this.#live();valid(!this.#pending&&!this.#accepted);check(z.zicomm_ingress_finish(this.#i))}
 close(failed=false){
  if(!this.#storage.length)return
  if(this.#sending){check(z.zicomm_egress_fail(this.#o));this.#sending=false;failed=true}
  if(this.#accepted)this.settle()
  // Release accepts both unaccepted and terminally rejected ingress.
  if(this.#pending){this.#pending=false;failed=true}
  check(z.zicomm_egress_release(this.#o));check(z.zicomm_ingress_release(this.#i))
  for(const id of this.#keys.keys())this.retire(id)
  const state=new Uint32Array(1)
  check(z.zicomm_session_state(this.#s,state))
  if(state[0]===0)check(failed?z.zicomm_session_fail(this.#s):z.zicomm_session_begin_close(this.#s))
  if(!failed&&state[0]<=1)check(z.zicomm_session_finish_close(this.#s))
  check(z.zicomm_session_release(this.#s));this.#free()
 }
 [Symbol.dispose](){this.close()}
}
