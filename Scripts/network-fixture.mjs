import { createServer } from 'node:http'
import { createServer as secureServer } from 'node:https'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import assert from 'node:assert/strict'

const file = readFileSync('TestMedia/playback.mp4')
const dir = process.argv[2]
const password = process.env.SCENEO_FIXTURE_PASSWORD
if (!password && dir !== '--demo') throw new Error('Missing ephemeral fixture password')
const auth = 'Basic '+Buffer.from('viewer:'+password).toString('base64')
const dav = '/dav/'
const media = '/dav/Test%20video.mp4'
const etag = '"sceneo-fixture-1"'

function handle(req,res) {
  const end = (code,body='',headers={}) => { res.writeHead(code,headers); res.end(body) }
  if (req.url === '/health') return end(200,'ready')
  if (req.url === '/redirect') return end(302,'',{Location:'/movie.mp4'})
  if (req.url === '/ignore') return end(200,'not a range')
  if (req.url?.startsWith(dav) && (!req.socket.encrypted || req.headers.authorization !== auth)) return end(403)
  if (req.method === 'PROPFIND' && req.url === dav && req.headers.depth === '1') {
    return end(207,'<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">'+
      [dav,media,'https://example.invalid/dav/foreign.mp4'].map(href=>
        '<D:response><D:href>'+href+'</D:href><D:propstat><D:prop><D:resourcetype>'+
        (href===dav?'<D:collection/>':'')+'</D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
      ).join('')+'</D:multistatus>',{'Content-Type':'application/xml'})
  }
  if (req.method !== 'GET' || ![media,'/movie.mp4'].includes(req.url)) return end(404)
  if (req.headers['if-match'] && req.headers['if-match'] !== etag) return end(412)
  const match = /^bytes=(\d+)-(\d+)$/.exec(req.headers.range ?? '')
  if (!match) return end(416)
  const start = +match[1], last = +match[2]
  if (last < start || last >= file.length || last-start >= 262144) return end(416)
  return end(206,file.subarray(start,last+1),{'Content-Type':'video/mp4','Accept-Ranges':'bytes',
    'Content-Length':last-start+1,'Content-Range':'bytes '+start+'-'+last+'/'+file.length,ETag:etag})
}

const server = createServer(handle)
await new Promise(resolve=>server.listen(18781,'127.0.0.1',resolve))
if(dir === '--demo') {
  console.log('On this Mac’s iOS simulator, open Network and enter http://127.0.0.1:18781/movie.mp4')
  console.log('Enable local HTTP, tap Stream video, and stop this server with Ctrl+C when done.')
} else if(dir === '--check') {
  try {
    const root='http://127.0.0.1:18781'
    const get = (path,headers={})=>fetch(root+path,{headers,redirect:'manual'})
    const part=await get('/movie.mp4',{Range:'bytes=125-224'})
    assert.equal(part.status,206)
    assert.deepEqual(Buffer.from(await part.arrayBuffer()),file.subarray(125,225))
    assert.equal((await get('/movie.mp4')).status,416)
    assert.equal((await get('/redirect')).status,302)
    assert.equal((await get('/dav/')).status,403)
    assert.equal((await get('/movie.mp4',{Range:'bytes=1-2','If-Match':'"wrong"'})).status,412)
    console.log('Loopback range, redirect, revision and authentication fixtures passed')
  } finally {server.close()}
} else {
  const tls = secureServer({cert: readFileSync(join(dir,'server.crt')),key: readFileSync(join(dir,'server.key'))}, handle)
  tls.listen(18782,'127.0.0.1')
}
