// Independent DSS4 peer for the isolated Linux smoke test.
import crypto from 'node:crypto'
import net from 'node:net'
import fs from 'node:fs'
const native = !!process.env.DSS_NATIVE
const reverse = !!process.env.DSS_REVERSE
import dgram from 'node:dgram'
import assert from 'node:assert/strict'
const {privateKey, publicKey} = crypto.generateKeyPairSync('x25519')
const der = publicKey.export({format:'der',type:'spki'})
const pub = der.subarray(-32)
if(reverse){
  // Seed only the disposable namespace's pairing with a known test key.
  const dir=process.env.XDG_STATE_HOME+'/tidalock'
  fs.mkdirSync(dir,{mode:0o700})
  fs.writeFileSync(dir+'/pair',Buffer.concat([crypto.randomBytes(32),pub]),{mode:0o600})
}
const udp = dgram.createSocket('udp4')
let peer
udp.on('message',(data,source)=>{
  const hello = JSON.parse(data)
  if(hello.role !== 'main') return
  assert.equal(hello.service,'DSS4')
  assert.equal(hello.physicalKeys,true)
  assert.equal(hello.tiles,process.env.DSS_LEGACY ? null : 1)
  if(process.env.DSS_HEADLESS)assert.equal(hello.adaptive,true)
  peer = Buffer.from(hello.key,'base64')
  udp.send(JSON.stringify({role:'secondary',service:'DSS4',name:'Fixture',model:'macmini',
    key:pub.toString('base64'),ready:true,tiles:1,desktop:native||reverse?1:undefined}),49378,source.address)
})
udp.bind(49378)
const join = Buffer.concat
function u32(n,le=false){
  const b=Buffer.alloc(4)
  if(le)b.writeUInt32LE(n)
  else b.writeUInt32BE(n)
  return b
}
function counter(n){
  const b=Buffer.alloc(8)
  b.writeBigUInt64BE(BigInt(n))
  return b
}
net.createServer(async socket=>{
  const host=crypto.randomBytes(32)
  socket.write(host)
  let pending=Buffer.alloc(0)
  const chunks=socket[Symbol.asyncIterator]()
  async function read(n){
    while(pending.length<n){
      const {value,done}=await chunks.next()
      assert(!done)
      pending=join([pending,value])
    }
    const result=pending.subarray(0,n)
    pending=pending.subarray(n)
    return result
  }
  const viewer=await read(32)
  const shared=crypto.diffieHellman({privateKey, publicKey:crypto.createPublicKey({
    key:join([der.subarray(0,-32),peer]),type:'spki',format:'der'})})
  const key=role=>Buffer.from(crypto.hkdfSync('sha256',shared,
    join([Buffer.from('DSS4'),pub,peer,host,viewer]),role,32))
  let sent=0,received=0
  function send(data){
    const iv=crypto.randomBytes(12)
    const cipher=crypto.createCipheriv('aes-256-gcm',key('display'),iv)
    cipher.setAAD(counter(sent++))
    socket.write(join([u32(data.length+28),iv,cipher.update(data),cipher.final(),cipher.getAuthTag()]))
  }
  async function receive(){
    const box=await read((await read(4)).readUInt32BE())
    const cipher=crypto.createDecipheriv('aes-256-gcm',key('input'),box.subarray(0,12))
    cipher.setAAD(counter(received++))
    cipher.setAuthTag(box.subarray(-16))
    return join([cipher.update(box.subarray(12,-16)),cipher.final()])
  }
  const tiles=!process.env.DSS_LEGACY
  const offer=tiles ? Buffer.from('TIL1x') : Buffer.from('ready')
  send(offer)
  if(reverse){
    assert.deepEqual(await receive(),Buffer.from([82,69,86,49,0]))
    if(process.env.DSS_HEADLESS){
      // Only run in a disposable compositor with no active physical outputs.
      const requests=[[2940,1912,60,2],[3024,1964,120,2],[1512,982,120,1],[3024,1964,120,2],[6016,3384,60,2]]
      for(const [i,[w,h,hz,scale]] of requests.entries()){
        const first=i===0
        const mode=join([Buffer.from('MODE'),Buffer.of(w>>8,w&255,h>>8,h&255,scale,hz)])
        send(first?join([Buffer.of(0),mode]):mode)
        const header=join([Buffer.from('SIZE'),mode.subarray(4,8)])
        async function frame(){
          const parts=[]
          for(;;){
            const p=await receive()
            assert(p.length<=524288)
            parts.push(p)
            if(p.length<524288)return join(parts)
          }
        }
        let size=await frame()
        while(!first && size.length!==8){send(Buffer.of(0));size=await frame()}
        assert.deepEqual(size,header)
        const packet=await frame()
        let offset=4
        for(let y=0;y<h;y+=64)for(let x=0;x<w;x+=128){
          assert.equal(packet.readUInt16LE(offset),y/64*Math.max(40,Math.ceil(w/128))+x/128)
          const n=packet.readUInt16LE(offset+2)
          const tw=Math.min(128,w-x),th=Math.min(64,h-y)
          assert(n>0 && (n<=tw*th*4||n===65535))
          assert.deepEqual(packet.subarray(offset+4,offset+8),Buffer.of(0,0,tw,th))
          offset+=8+(n===65535?4:n)
        }
        assert.equal(offset,packet.length)
        send(Buffer.of(0))
        console.log('PASS: authenticated headless keyframe',w,h,hz,scale+'×')
      }
      socket.end(()=>process.exit(0))
      return
    }
    send(Buffer.of(0))
    const pieces=[]
    for(;;){
      const p=await receive()
      assert(p.length<=524288)
      pieces.push(p)
      if(p.length<524288)break
    }
    const packet=join(pieces)
    let offset=4
    for(let id=0;id<1800;id++){
      assert.equal(packet.readUInt16LE(offset),id)
      const n=packet.readUInt16LE(offset+2)
      assert(n>0 && (n<=32768||n===65535))
      assert.deepEqual(packet.subarray(offset+4,offset+8),Buffer.of(0,0,128,64))
      offset+=8+(n===65535?4:n)
    }
    assert.equal(offset,packet.length)
    send(Buffer.of(0))
    // Keep draining until the sender processes the ACK, even on a changing desktop.
    const ready=process.env.XDG_STATE_HOME+"/ready"
    const deadline=Date.now()+5000
    socket.resume()
    while(!fs.existsSync(ready)){
      assert(Date.now()<deadline,"Linux did not consume the frame ACK")
      await new Promise(resolve=>setTimeout(resolve,10))
    }
    console.log('PASS: decrypted reverse Wayland frame, all 1800 tiles')
    socket.end(()=>process.exit(0))
    return
  }
  assert.deepEqual(await receive(),native?Buffer.from('NAT1x'):offer)
  const control=!process.env.DSS_WAYLAND_TEST
  send(Buffer.of(control ? 1 : 0))
  let cursorSent=false
  function onMotion(event){
    if(!tiles || !control || event.kind!=='move' || cursorSent)return
    assert.equal(event.cursorShapes,true)
    cursorSent=true
    send(Buffer.from('CURS\x01'))
    // The next delta still uses the original reference and earns one ACK.
    send(join([Buffer.alloc(4),Buffer.of(0,0,255,255,0,0,128,64,0,255,0,255)]))
  }
  if(native){
    const w=2560,h=1666
    send(Buffer.of(w>>8,w&255,h>>8,h&255))
    const keyframe=[Buffer.alloc(4)]
    for(let y=0;y<h;y+=64)for(let x=0;x<w;x+=128){
      const id=y/64*40+x/128
      keyframe.push(Buffer.of(id&255,id>>8,255,255,0,0,Math.min(128,w-x),Math.min(64,h-y),0,y===0?255:0,y===0?0:255,255))
    }
    send(join(keyframe))
  } else if (tiles) {
    function record(id, color) {
      const header=Buffer.of(id&255,id>>8,255,255,0,0,128,64)
      return join([header,color])
    }
    // Include 16 incompressible raw tiles so the first frame crosses a record boundary.
    const red=Buffer.of(0,0,255,255)
    const keyframe=join([Buffer.alloc(4),...Array.from({length:1800},(_,i)=>
      i<16 ? join([Buffer.of(i,0,0,128,0,0,128,64),Buffer.alloc(32768,red)]) : record(i,red))])
    for(let i=0;i<=keyframe.length;i+=524288)send(keyframe.subarray(i,i+524288))
    send(join([Buffer.alloc(4),...Array.from({length:40},(_,i)=>record(i,Buffer.of(0,255,0,255)))]))
    let acks=0
    while(acks<2){
      const msg=await receive()
      if(msg.length===1){if(msg[0]===0)acks++}
      else onMotion(JSON.parse(msg))
    }
    console.log('PASS: TIL1 120 Hz, chunked keyframe and two decode ACKs')
  } else {
  const band=color=>{
    const pixels=Buffer.alloc(5120*60*4,Buffer.from(color))
    return join([u32(pixels.length,true),pixels])
  }
  send(join(Array(48).fill(band([0,0,255,255]))))
  // LZ4 sequence with one BGRA literal, a distance-4 match and eight final literals.
  const green=Buffer.of(0,255,0,255)
  const size=5120*60*4
  const extra=size-4-8-19
  const block=join([Buffer.of(0x4f),green,Buffer.of(4,0),Buffer.alloc(Math.floor(extra/255),255),
    Buffer.of(extra%255,0x80),green,green])
  const compressed=join([Buffer.from("bv41"),u32(size,true),u32(block.length,true),block,Buffer.from("bv4$")])
  send(join([u32(compressed.length,true),compressed,Buffer.alloc(47*4)]))
  }
  function tamper(){
    socket.end(join([u32(29),Buffer.alloc(29)]),()=>process.exit(0))
  }
  if(process.env.DSS_WAYLAND_TEST){setTimeout(tamper,1200);return}
  let click=false,keyDown=false
  let remaining=tiles ? (native ? 2 : 1) : 0
  while(!keyDown || remaining>0){
    const message=await receive()
    if(message.length===1){
      if(message[0]===0)assert(--remaining>=0,'unexpected frame ACK')
      continue
    }
    const event=JSON.parse(message)
    onMotion(event)
    if(event.kind==='down'){
      assert(Math.abs(event.x-.5)<.01 && Math.abs(event.y-(native?360/833:.5))<.01)
      click=true
    }
    if(event.kind==='keyDown'){
      assert(click)
      assert.equal(event.key,0)
      if(tiles)assert(cursorSent,'missing cursor opt-in motion')
      keyDown=true
    }
  }
  if(tiles)console.log('PASS: cursor opt-in and subsequent tile ACK')
  console.log('PASS: discovery, authentication, rendered frame, pointer and key')
  tamper()
}).listen(49379)
