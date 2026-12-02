// SPDX-License-Identifier: LGPL-3.0-only
//
// ZKPassport's bridge (`wss://bridge.zkpassport.id`) tells the ZKPassport app the Origin header the request's creator connected
// with, and the app compares it with the request's domain. A WebView page can only send its own origin (`http://127.0.0.1:<port>`),
// which is never the poll's domain. So the page's `WebSocket` for the bridge is a proxy: the host app opens the real socket (dart:io,
// which can set the Origin header) and relays its frames. Every other WebSocket stays native.

type Json = Record<string, unknown>

type HostSend = (message: Json) => void

const BRIDGE_PREFIX = 'wss://bridge.zkpassport.id'

class ProxySocket extends EventTarget {
  static readonly CONNECTING = 0
  static readonly OPEN = 1
  static readonly CLOSING = 2
  static readonly CLOSED = 3
  readonly CONNECTING = 0
  readonly OPEN = 1
  readonly CLOSING = 2
  readonly CLOSED = 3
  readyState = 0
  binaryType = 'blob'
  protocol = ''
  extensions = ''
  bufferedAmount = 0
  onopen: ((event: Event) => void) | null = null
  onmessage: ((event: MessageEvent) => void) | null = null
  onerror: ((event: Event) => void) | null = null
  onclose: ((event: CloseEvent) => void) | null = null
  readonly id: number

  constructor(
    readonly url: string,
    private readonly host: HostSend,
    private readonly registry: Map<number, ProxySocket>,
    id: number,
  ) {
    super()
    this.id = id
    registry.set(id, this)
    host({ type: 'ws', op: 'connect', id, url })
  }

  send(data: string) {
    if (this.readyState !== 1) throw new DOMException('The socket is not open', 'InvalidStateError')
    this.host({ type: 'ws', op: 'send', id: this.id, data })
  }

  close(code?: number, reason?: string) {
    if (this.readyState >= 2) return
    this.readyState = 2
    this.host({ type: 'ws', op: 'close', id: this.id, code, reason })
  }

  private fire(event: Event, handler: ((event: never) => void) | null) {
    handler?.call(this, event as never)
    this.dispatchEvent(event)
  }

  /** A frame from the host: `open`, `message`, `error` or `close` of the real socket. */
  deliver(message: Json) {
    switch (message.op) {
      case 'open':
        this.readyState = 1
        this.fire(new Event('open'), this.onopen)
        break
      case 'message':
        this.fire(new MessageEvent('message', { data: message.data }), this.onmessage)
        break
      case 'error':
        this.fire(new Event('error'), this.onerror)
        break
      case 'close':
        this.readyState = 3
        this.registry.delete(this.id)
        this.fire(new CloseEvent('close', { code: Number(message.code ?? 1006), reason: String(message.reason ?? ''), wasClean: Boolean(message.wasClean) }), this.onclose)
        break
    }
  }
}

/** Replaces `WebSocket` so that bridge sockets go through the host. Returns the function that routes host frames to their socket. */
export function installBridgeSocketProxy(host: HostSend): (message: Json) => void {
  const registry = new Map<number, ProxySocket>()
  let nextId = 1
  const NativeWebSocket = globalThis.WebSocket
  globalThis.WebSocket = new Proxy(NativeWebSocket, {
    construct(target, args: ConstructorParameters<typeof WebSocket>) {
      const url = String(args[0])
      if (url.startsWith(BRIDGE_PREFIX)) return new ProxySocket(url, host, registry, nextId++) as unknown as WebSocket
      return new target(...args)
    },
  })
  return (message) => registry.get(Number(message.id))?.deliver(message)
}
