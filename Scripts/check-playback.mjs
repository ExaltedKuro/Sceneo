import { execFileSync } from 'node:child_process'
import assert from 'node:assert/strict'

const ffmpeg = process.argv[2] || 'ffmpeg'
function decode(...args) {
  return execFileSync(ffmpeg, ['-nostdin','-loglevel','error','-xerror','-i','TestMedia/playback.mp4',
    ...args, 'pipe:1'], { maxBuffer: 4 * 1024 * 1024 })
}

for (const [language,expected] of [['eng',330],['spa',660]]) {
  const pcm = decode('-map', '0:a:m:language:'+language, '-ac', '1', '-ar', '48000', '-f', 's16le')
  const samples = pcm.length / 2
  assert(Math.abs(samples / 48000 - 12) < 0.1)
  let crossings = 0, peak = 0, previous = 0
  for (let i = 0; i < pcm.length; i += 2) {
    const value = pcm.readInt16LE(i)
    if (previous <= 0 && value > 0) crossings++
    previous = value
    peak = Math.max(peak,Math.abs(value))
  }
  const frequency = crossings * 48000 / samples
  assert(Math.abs(frequency - expected) < 5)
  assert(peak > 100 && peak < 1000)
  console.log(language, frequency.toFixed(1), 'Hz, peak',peak)
}
const pixels = decode('-map','0:v:0','-vf','scale=32:18','-pix_fmt','gray','-f','rawvideo')
assert.equal(pixels.length,32*18*180)
assert(!pixels.subarray(0,576).equals(pixels.subarray(-576)))
console.log('180 H.264 frames and both AAC streams decoded')
for(const [language,line] of [['eng','Color bars'],['spa','Barras de color']]){
  const text = decode('-map', '0:s:m:language:'+language, '-f', 'srt').toString('utf8')
  assert(text.includes(line))
  assert(text.includes('00:00:04,000 --> 00:00:07,500'))
}
console.log('English and Spanish embedded subtitle text and timing passed')
