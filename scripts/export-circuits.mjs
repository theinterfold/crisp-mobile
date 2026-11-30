// Copies the compiled CRISP circuits out of @crisp-e3/sdk so the native core proves exactly what
// the web SDK proves:
//   cd scripts && npm install && npm run export-circuits
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { createRequire } from 'node:module'

const out = process.argv[2]
const require = createRequire(join(process.cwd(), 'package.json'))
const sdkDir = join(require.resolve('@crisp-e3/sdk'), '..')
const keep = (c) => ({ noir_version: c.noir_version, hash: c.hash, abi: c.abi, bytecode: c.bytecode })

for (const preset of ['insecure-64', 'secure-8192']) {
  const { loadCircuits } = await import(`@crisp-e3/sdk/${preset}`)
  const bundle = await loadCircuits()
  mkdirSync(join(out, preset), { recursive: true })
  const names = { userDataEncryption: 'user_data_encryption', crisp: 'crisp', crispOnchain: 'crisp_onchain' }
  for (const [key, file] of Object.entries(names)) {
    writeFileSync(join(out, preset, `${file}.json`), JSON.stringify(keep(bundle[key])))
    console.log(`${preset}/${file}.json`)
  }
}

// The fold circuits are preset-independent and inlined in the SDK bundle as object literals.
const source = readFileSync(join(sdkDir, 'index.js'), 'utf8')
for (const [variable, file] of [['crisp_fold_default', 'fold'], ['crisp_onchain_fold_default', 'fold_onchain']]) {
  const start = source.indexOf(`var ${variable} = `) + `var ${variable} = `.length
  const end = source.indexOf('};\n', start) + 1
  const circuit = new Function(`return (${source.slice(start, end)})`)()
  writeFileSync(join(out, `${file}.json`), JSON.stringify(keep(circuit)))
  console.log(`${file}.json`)
}
