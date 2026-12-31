import {DatabaseSync} from 'node:sqlite'
import {readFileSync, mkdtempSync, unlinkSync, rmdirSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {join} from 'node:path'
import {performance} from 'node:perf_hooks'
import assert from 'node:assert/strict'

const source = readFileSync('Core/Catalog.swift', 'utf8')
const schema = source.split('"""')[1]
const queries = [...source.matchAll(/try query\("([^"]+)"/g)].map(match => match[1])
const folder = mkdtempSync(join(tmpdir(), 'sceneo-test-'))
const path = join(folder,'synthetic.sqlite')
const count = 10000
let db
function query(prefix) {
  const sql = queries.find(value => value.startsWith(prefix))
  assert(sql, prefix)
  return db.prepare(sql)
}
function measure(label, test) {
  const start = performance.now()
  test()
  console.log(label, (performance.now()-start).toFixed(1),'ms')
}
try {
  db = new DatabaseSync(path)
  db.exec('PRAGMA foreign_keys=ON')
  db.exec(schema)
  const insert = query('INSERT INTO movies')
  const save = query('UPDATE movies SET position')
  const add = query('INSERT INTO bookmarks')
  const watch = query('UPDATE organization SET watched')
  measure('Batch seed 10,000 titles and 20,000 bookmarks', () => {
    db.exec('BEGIN')
    for(let i=0;i<count;i++){
      const id = String(i)
      insert.run(id, 'Example '+id)
      save.run(String(i+1),id)
      add.run(id+'b',id,'25','End')
      add.run(id+'a',id,'5','Start')
      if (i%2===0) watch.run('1',id)
    }
    db.exec('COMMIT')
  })
  db.exec('BEGIN')
  insert.run('incomplete','Interrupted import')
  db.close()
  db = new DatabaseSync(path)
  db.exec('PRAGMA foreign_keys=ON')
  measure('Reopen and run startup schema', () => db.exec(schema))
  const list = query('SELECT id,title')
  let rows
  measure('Read all joined rows into Node', () => { rows = list.all() })
  assert.equal(rows.length,count)
  for(const [index,row] of rows.entries()){
    const i = count-index-1
    assert.equal(row.id,String(i))
    assert.equal(row.position,i%2===0?0:i+1)
    assert.equal(row.watched,i%2===0?1:0)
  }
  const marks = query('SELECT id,seconds')
  measure('Read 1,000 ordered bookmark pairs',()=>{
    for(let i=0;i<1000;i++) assert.deepEqual(marks.all(String(i)).map(row=>row.seconds),[5,25])
  })
  assert.match(db.prepare('EXPLAIN QUERY PLAN '+queries.find(q=>q.startsWith('SELECT id,seconds'))).all('1').map(row=>row.detail).join(' '), /bookmark_time/)
  assert.equal(db.prepare('PRAGMA integrity_check').get().integrity_check,'ok')
  assert.equal(db.prepare('PRAGMA foreign_key_check').all().length,0)
  console.log('Reopen, interrupted transaction rollback, watch state, order, index and integrity passed')
} finally {
  if(db?.isOpen) db.close()
  unlinkSync(path)
  rmdirSync(folder)
}
