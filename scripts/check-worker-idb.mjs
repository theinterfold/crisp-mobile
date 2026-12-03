// Fails when a chunk the engine worker loads mentions IndexedDB: the worker proves natively and must not use bb.js's IndexedDB SRS cache
// (see vite.config.ts). Walks every `./chunk.js` reference (static and dynamic imports, worker URLs) from every worker entry chunk of web/dist.
import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const assets = resolve(dirname(fileURLToPath(import.meta.url)), '../web/dist/assets')
const entries = readdirSync(assets).filter((name) => /^(?:.*\.)?worker-.*\.js$/.test(name))
const seen = new Set()
const offenders = []
const visit = (name) => {
  // A string that looks like a chunk name but is not one (a module path inside a library) is not a reference.
  if (seen.has(name) || !existsSync(join(assets, name))) return
  seen.add(name)
  const source = readFileSync(join(assets, name), 'utf8')
  if (/indexedDB/.test(source)) offenders.push(name)
  for (const [, target] of source.matchAll(/["'`]\.\/([A-Za-z0-9_.-]+\.js)["'`]/g)) visit(target)
}
entries.forEach(visit)
console.log(`worker chunks checked: ${seen.size} (from ${entries.join(', ')})`)
if (offenders.length > 0) {
  console.error(`IndexedDB is referenced by chunks of the engine worker: ${offenders.join(', ')}`)
  process.exit(1)
}
