import {Session,version} from "./index"
using s=new Session(1)
s.open(1)
const {wire}=s.commit(1,new Uint8Array([42]))
s.sent();s.feed(wire)
if(s.accept().payload[0]!==42)throw Error()
s.settle()
console.log(version())
