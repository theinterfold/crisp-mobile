// SPDX-License-Identifier: LGPL-3.0-only
//
// Page script: starts the Aztec worker (worker.ts) and bridges it to the Flutter host.
//   Flutter -> page: window.spike.run(json)           (webview_flutter runJavaScript)
//   page -> Flutter: SpikeChannel.postMessage(json)   (webview_flutter JavaScriptChannel)
// The page also shows a log and buttons so it works in a desktop browser (`npm run dev`) without Flutter.

type Json = Record<string, any>

declare global {
  interface Window {
    SpikeChannel?: { postMessage(message: string): void }
    spike: { run(request: string): Promise<void> }
  }
}

const ACCOUNT_KEY = 'aztec-spike:account:v1'
const logEl = document.getElementById('log')!
const envEl = document.getElementById('env')!

function toHost(message: Json) {
  window.SpikeChannel?.postMessage(JSON.stringify(message))
}

function show(text: string) {
  const line = document.createElement('div')
  line.textContent = text.slice(0, 400)
  logEl.appendChild(line)
  if (logEl.childElementCount > 300) logEl.removeChild(logEl.firstChild!)
}

const worker = new Worker(new URL('./worker.ts', import.meta.url), { type: 'module' })

worker.onmessage = (event: MessageEvent<Json>) => {
  const message = event.data
  if (message.type === 'log') show(`${message.level} ${message.text}`)
  if (message.type === 'phase') show(`[phase] ${message.name} ${message.state} ${message.ms ?? ''}`)
  if (message.type === 'ready') {
    // The page's own view of the environment: a Worker can be isolated differently from its page.
    const page = { pageCrossOriginIsolated: crossOriginIsolated, pageSharedArrayBuffer: typeof SharedArrayBuffer !== 'undefined' }
    message.env = { ...message.env, ...page }
    envEl.textContent = JSON.stringify(message.env, null, 1)
  }
  if (message.type === 'result' && message.cmd === 'connect' && message.ok) {
    localStorage.setItem(ACCOUNT_KEY, JSON.stringify(message.result.storedAccount))
  }
  toHost(message)
}
worker.onerror = (event) => toHost({ type: 'log', level: 'error', text: `worker crashed: ${event.message} @ ${event.filename}:${event.lineno}` })

window.spike = {
  async run(request: string) {
    const message = JSON.parse(request)
    if (message.cmd === 'connect') {
      const stored = localStorage.getItem(ACCOUNT_KEY)
      if (stored) message.args = { ...message.args, account: JSON.parse(stored) }
    }
    worker.postMessage(message)
  },
}

const buttons = document.getElementById('buttons')!
for (const [label, cmd, args] of [
  ['env', 'env', {}],
  ['connect wasm', 'connect', { backend: 'wasm' }],
  ['connect native', 'connect', { backend: 'native' }],
  ['crisp', 'connectCrisp', {}],
  ['logs', 'readLogs', {}],
  ['simulate get_config', 'simulateConfig', {}],
  ['send empty tx', 'sendEmptyTx', {}],
] as [string, string, Json][]) {
  const b = document.createElement('button')
  b.textContent = label
  b.onclick = () => window.spike.run(JSON.stringify({ id: Date.now(), cmd, args }))
  buttons.appendChild(b)
}
