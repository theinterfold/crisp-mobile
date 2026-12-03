// SPDX-License-Identifier: LGPL-3.0-only
// Same toolchain as the CRISP poll app (crisp-signal/app/vite.config.ts), minus React and the API plugin.
import { readFile } from 'node:fs/promises'
import type { Plugin as EsbuildPlugin } from 'esbuild'
import type { Plugin } from 'vite'
import { fileURLToPath } from 'node:url'
import { defineConfig } from 'vite'
import { nodePolyfills } from 'vite-plugin-node-polyfills'

/** The PXE's SQLite store starts a worker from `new URL('./worker.js', import.meta.url)`; see the poll app. */
function sqliteWorkerUrl(): EsbuildPlugin {
  return {
    name: 'sqlite-worker-url',
    setup(build) {
      build.onLoad({ filter: /@aztec-labs\/kv-store\/dest\/sqlite-opfs\/store\.js$/ }, async ({ path }) => {
        const source = await readFile(path, 'utf8')
        const worker = path.replace(/store\.js$/, 'worker.js')
        return { contents: source.replace("new URL('./worker.js', import.meta.url)", `new URL('/@fs${worker}', import.meta.url)`), loader: 'js' }
      })
    },
  }
}

/**
 * bb.js caches its SRS in IndexedDB through idb-keyval, in a connection kept for the life of the worker. The engine worker proves natively
 * and needs none of it, and WebKit fails such a connection ("Attempt to get a record from database without an in-progress transaction",
 * or a rejection with `null`) once iOS has suspended the app. In the worker's bundle idb-keyval is replaced by a module that fails loudly,
 * so a path that still reaches it says so, and `scripts/check-worker-idb.mjs` fails the build if the worker's chunks mention IndexedDB.
 */
function noIndexedDbInWorker(): Plugin {
  const id = '\0idb-keyval-disabled'
  const fail = `throw new Error('IndexedDB is disabled in the engine worker: something created a WASM Barretenberg instead of the native one')`
  return {
    name: 'no-indexeddb-in-worker',
    enforce: 'pre',
    resolveId: (source) => (source === 'idb-keyval' ? id : undefined),
    load: (loaded) =>
      loaded === id
        ? ['get', 'set', 'del', 'clear', 'keys', 'values', 'entries', 'getMany', 'setMany', 'delMany', 'update', 'createStore', 'promisifyRequest']
            .map((name) => `export const ${name} = () => { ${fail} }`)
            .join('\n')
        : undefined,
  }
}

export default defineConfig({
  // Relative URLs: the app serves the bundle from the root of its loopback server.
  base: './',
  define: { global: 'globalThis' },
  optimizeDeps: {
    esbuildOptions: { target: 'esnext', plugins: [sqliteWorkerUrl()] },
    include: ['@crisp-e3/sdk > poseidon-lite'],
    exclude: [
      '@noir-lang/noirc_abi',
      '@noir-lang/acvm_js',
      '@noir-lang/noir_js',
      '@aztec-foundation/bb.js',
      '@aztec-foundation/noir-acvm_js',
      '@aztec-foundation/noir-noirc_abi',
      '@aztec/bb.js',
      '@crisp-e3/sdk',
    ],
  },
  // The ACVM, wrapped to name non-Error failures (src/acvm-shim.ts). Everything that imports it, the PXE's simulator included, gets the shim.
  resolve: { alias: [{ find: /^@aztec-foundation\/noir-acvm_js$/, replacement: fileURLToPath(new URL('./src/acvm-shim.ts', import.meta.url)) }] },
  worker: { format: 'es', plugins: () => [noIndexedDbInWorker()] },
  // esnext keeps top-level await native; the SDK's wasm loaders rely on it.
  build: { target: 'esnext', outDir: 'dist', emptyOutDir: true, chunkSizeWarningLimit: 100000 },
  plugins: [nodePolyfills({ include: ['buffer'] })],
  server: { port: 5181 },
})
