// SPDX-License-Identifier: LGPL-3.0-only
//
// The page of the hidden WebView: relays commands between the Flutter host and the Aztec worker (worker.ts), and does the work that
// needs no Aztec stack on the main thread: Ethereum reads (l1.ts) and the ZKPassport request (passport.ts).
//   host -> page: window.engine.recv(json)           (webview_flutter runJavaScript)
//   page -> host: Engine.postMessage(json)           (webview_flutter JavaScriptChannel)
import { createL1 } from './l1'
import { cancelPassportRequest, passportState, startPassportRequest, type PassportArgs } from './passport'
import { installBridgeSocketProxy } from './wsproxy'

type Json = Record<string, unknown>
type Command = { id: number; cmd: string; args?: Json }

declare global {
  interface Window {
    Engine?: { postMessage(message: string): void }
    engine: { recv(message: string): void }
  }
}

const toHost = (message: Json) => window.Engine?.postMessage(JSON.stringify(message))
const reply = (id: number, cmd: string, ok: boolean, result?: unknown, error?: string) => toHost({ type: 'result', id, cmd, ok, result, error })

const deliverToSocket = installBridgeSocketProxy(toHost)

const worker = new Worker(new URL('./worker.ts', import.meta.url), { type: 'module' })
worker.onmessage = (event: MessageEvent<Json>) => toHost(event.data)
worker.onerror = (event) => toHost({ type: 'log', level: 'error', text: `worker crashed: ${event.message} @ ${event.filename}:${event.lineno}` })

let l1: ReturnType<typeof createL1> | undefined
const needL1 = () => {
  if (!l1) throw new Error('init first')
  return l1
}

async function environment(): Promise<Json> {
  let opfs = false
  try {
    opfs = !!(await navigator.storage.getDirectory())
  } catch {
    opfs = false
  }
  return {
    userAgent: navigator.userAgent,
    origin: location.origin,
    secureContext: isSecureContext,
    crossOriginIsolated,
    indexedDB: typeof indexedDB !== 'undefined',
    opfs,
    storagePersisted: (await navigator.storage?.persisted?.().catch(() => undefined)) ?? undefined,
  }
}

/** Commands the page answers itself. Everything else goes to the worker. */
const pageCommands: Record<string, (args: Json) => Promise<unknown> | unknown> = {
  env: environment,
  // The host's watchdog: a page WebKit suspended in the background answers only once it runs again.
  ping: () => ({ visibility: document.visibilityState }),
  'l1.init': (args) => {
    l1 = createL1({ chainId: Number(args.chainId), rpcUrl: String(args.rpcUrl), board: args.board as `0x${string}`, interfold: args.interfold as `0x${string}`, ipfsGateway: String(args.ipfsGateway) })
    return { ok: true }
  },
  'l1.deployment': () => needL1().deployment(),
  'l1.boardRounds': () => needL1().boardRounds(),
  'l1.round': (args) => needL1().round(BigInt(String(args.e3Id)), args.withScope === true),
  'l1.blockTimestamp': () => needL1().blockTimestamp(),
  'passport.start': (args) => startPassportRequest(args as unknown as PassportArgs, (event) => toHost({ type: 'passport', ...event })),
  'passport.state': () => passportState(),
  'passport.cancel': () => {
    cancelPassportRequest()
    return { ok: true }
  },
}

window.engine = {
  recv(raw: string) {
    const message = JSON.parse(raw) as Json
    if (message.type === 'ws') {
      deliverToSocket(message)
      return
    }
    const { id, cmd, args } = message as unknown as Command
    // A page WebKit counts as hidden is suspended in the background: say so before the command that will suffer.
    if (document.visibilityState !== 'visible') diag(`WARNING the page is ${document.visibilityState} before command ${cmd} (${clock()})`)
    const handler = pageCommands[cmd]
    if (!handler) {
      worker.postMessage({ id, cmd, args })
      return
    }
    Promise.resolve()
      .then(() => handler(args ?? {}))
      .then((result) => reply(id, cmd, true, result))
      .catch((error: unknown) => reply(id, cmd, false, undefined, error instanceof Error ? error.message : String(error)))
  },
}

// Diagnostics: is the engine page visible to WebKit, and does its main thread stall? (see engine.dart `diagLog`)
const clock = () => new Date().toISOString().slice(11, 23)
const diag = (text: string) => toHost({ type: 'diag', source: 'page', text })
diag(`visibility ${document.visibilityState}, hidden=${document.hidden}, focus=${document.hasFocus()}, ${innerWidth}x${innerHeight}`)
document.addEventListener('visibilitychange', () => diag(`visibilitychange -> ${document.visibilityState} at ${clock()}`))
window.addEventListener('pagehide', () => diag(`pagehide at ${clock()}`))
window.addEventListener('pageshow', () => diag(`pageshow at ${clock()}`))
document.addEventListener('freeze', () => diag(`freeze at ${clock()}`))
document.addEventListener('resume', () => diag(`resume at ${clock()}`))
{
  let expected = performance.now() + 100
  setInterval(() => {
    const now = performance.now()
    const late = now - expected
    expected = now + 100
    if (late >= 1000) diag(`main thread stalled ${(late / 1000).toFixed(1)} s, ended ${clock()}, ${document.visibilityState}`)
  }, 100)
}

toHost({ type: 'pageReady' })
