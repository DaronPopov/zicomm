import {Native,valid} from "./native"
// Structural adapter for the immutable B01 peer harness.
export class Session {
 #s:Native
 #next=1
 #n:number
 constructor(n:number){this.#s=new Native(n);this.#n=n}
 open(id:number){valid(id===this.#next++&&id<=this.#n)}
 commit(id:number,p:Uint8Array){
  const wire=new Uint8Array(24+p.length)
  const seq=this.#s.send(id,p);this.#s.wire(wire);return {wire,seq}
 }
 feed(b:Uint8Array){
  const used=this.#s.feed(b);return {used,pending:this.#s.active}
 }
 sent(){this.#s.sent()}
 settle(){this.#s.settle()}
 finish(){this.#s.finish()}
 close(failed=false){this.#s.close(failed)}
 accept(){
  const payload=new Uint8Array(this.#s.length)
  this.#s.read(payload)
  return {payload,id:this.#s.id,seq:this.#s.seq,kind:this.#s.kind}
 }
}
