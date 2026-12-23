import {Native} from "./native"
using s=new Native(1)
s.send(1,new Uint8Array([42]))
s.local(true);s.sent()
const out=new Uint8Array(1)
s.read(out);s.settle()
if(out[0]!==42)throw Error()
console.log("B02 compiled exchange passed")
