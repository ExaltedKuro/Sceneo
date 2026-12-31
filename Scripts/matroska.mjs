// Rewrap only our silent 160x96 12fps baseline AVC fixture. It has one
// contiguous chunk, 72 samples, two keyframes and no B-frame reordering.
import { readFileSync, writeFileSync } from "node:fs"
import assert from "node:assert/strict"

const input = readFileSync("TestMedia/contrast.mp4")
const atom = name => {
  const i = input.indexOf(name)
  assert(i >= 4)
  return input.subarray(i + 4, i - 4 + input.readUInt32BE(i - 4))
}
const sizes = atom("stsz")
const offsets = atom("stco")
const sync = atom("stss")
const config = atom("avcC")
assert.equal(sizes.readUInt32BE(8), 72)
assert.equal(offsets.readUInt32BE(4), 1)
assert.equal(config[1], 66)
assert.equal(input.indexOf("ctts"), -1)
const keys = new Set(Array.from({length:sync.readUInt32BE(4)}, (_,i) => sync.readUInt32BE(8 + i*4)))
const join = (...buffers) => Buffer.concat(buffers)
const hex = s => Buffer.from(s, "hex")
const text = s => Buffer.from(s)
function element(id, ...chunks) {
  const payload = join(...chunks)
  assert(payload.length < 16383)
  const size = Buffer.alloc(2)
  size.writeUInt16BE(0x4000 + payload.length)
  return join(hex(id), size, payload)
}
const duration = Buffer.alloc(8)
duration.writeDoubleBE(6000)
const header = element("1a45dfa3", element("4282",text("matroska")),element("4287",hex("04")),element("4285",hex("02")))
const info = element("1549a966",element("2ad7b1",hex("0f4240")),element("4489",duration),
  element("4d80",text("Sceneo")),element("5741",text("Sceneo")))
const video = element("e0",element("b0",hex("a0")),element("ba",hex("60")))
const tracks = element("1654ae6b",element("ae",element("d7",hex("01")),element("73c5",hex("01")),
  element("83",hex("01")),element("86",text("V_MPEG4/ISO/AVC")),element("63a2",config),video))
let offset = offsets.readUInt32BE(8)
const blocks = []
for (let i = 0; i < 72; i++) {
  const length = sizes.readUInt32BE(12 + 4*i)
  const block = Buffer.alloc(4)
  block[0] = 0x81
  block.writeInt16BE(Math.round(i*1000/12),1)
  block[3] = keys.has(i+1) ? 0x80 : 0
  blocks.push(element("a3",block,input.subarray(offset,offset+length)))
  offset += length
}
assert.equal(offset - offsets.readUInt32BE(8), atom("mdat").length)
const cluster = element("1f43b675",element("e7",hex("00")),...blocks)
writeFileSync(process.argv[2],join(header,element("18538067",info,tracks,cluster)))
console.log("VLC check uses Matroska · 72 AVC samples")
