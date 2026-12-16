// Integration tests for Playground multi-endpoint wiring (R1, R11 to R15, R17,
// R18, R21). Drives real PlayRoute, DawnLspClient, dawnDiagnostics,
// ComparePane, and runWithFailover completely offline with fake sockets,
// fake fetch, and fake timers.
import { parseHTML } from 'linkedom'
import { EditorState } from '@codemirror/state'
import type { EditorView } from '@codemirror/view'
import { ComparePane } from '../src/compile-view'
import { playEndpoints } from '../src/endpoints'
import { dawnDiagnostics } from '../src/lint'
import {
  DAWN_LSP_URI,
  DawnLspClient,
  type LspSocket,
} from '../src/lsp'
import { PlayRoute, type RouteClock } from '../src/route'
import { runWithFailover, wireRouteToLsp } from '../src/route-wiring'

type Expect = (name: string, got: unknown, want: unknown) => void

class FakeClock implements RouteClock {
  private time = 2_000_000
  private nextId = 1
  private timers = new Map<number, { at: number; fn: () => void }>()

  now(): number {
    return this.time
  }

  setTimeout(fn: () => void, ms: number): unknown {
    const id = this.nextId++
    this.timers.set(id, { at: this.time + ms, fn })
    return id
  }

  clearTimeout(handle: unknown): void {
    this.timers.delete(handle as number)
  }

  async advance(ms: number): Promise<void> {
    const target = this.time + ms
    while (true) {
      let next: { id: number; at: number; fn: () => void } | null = null
      for (const [id, entry] of this.timers.entries()) {
        if (entry.at <= target && (!next || entry.at < next.at || (entry.at === next.at && id < next.id))) {
          next = { id, at: entry.at, fn: entry.fn }
        }
      }
      if (!next) break
      this.timers.delete(next.id)
      this.time = next.at
      next.fn()
      await flushMicrotasks()
    }
    this.time = target
    await flushMicrotasks()
  }
}

class MemoryStorage {
  readonly data = new Map<string, string>()
  getItem(key: string): string | null {
    return this.data.has(key) ? this.data.get(key)! : null
  }
  setItem(key: string, value: string): void {
    this.data.set(key, value)
  }
}

class FakeSocket implements LspSocket {
  readyState = 0
  protocol = ''
  onopen: (() => void) | null = null
  onmessage: ((event: { data: unknown }) => void) | null = null
  onerror: (() => void) | null = null
  onclose: (() => void) | null = null
  readonly sent: Record<string, any>[] = []

  constructor(readonly targetUrl: string, readonly requestedProtocol: string) {}

  open() {
    this.readyState = 1
    this.protocol = this.requestedProtocol
    this.onopen?.()
  }

  fail() {
    this.readyState = 3
    this.onerror?.()
    this.onclose?.()
  }

  receive(message: Record<string, unknown>) {
    this.onmessage?.({ data: JSON.stringify({ jsonrpc: '2.0', ...message }) })
  }

  send(data: string) {
    this.sent.push(JSON.parse(data))
  }

  close() {
    this.readyState = 3
  }
}

function jsonResp(status: number, body: unknown): Response {
  return {
    status,
    ok: status >= 200 && status < 300,
    json: async () => body,
  } as unknown as Response
}

async function flushMicrotasks(): Promise<void> {
  for (let i = 0; i < 14; i++) await Promise.resolve()
}

// Temporarily replace globalThis.setTimeout / clearTimeout / Date.now with a
// FakeClock so real LSPClient / DawnLspClient timers can be driven in 0 ms.
async function withFakeGlobalTimers<T>(fn: (clock: FakeClock) => Promise<T>): Promise<T> {
  const clock = new FakeClock()
  const savedSet = globalThis.setTimeout
  const savedClear = globalThis.clearTimeout
  const savedNow = Date.now
  globalThis.setTimeout = ((cb: (...args: unknown[]) => void, ms?: number, ...args: unknown[]) =>
    clock.setTimeout(() => cb(...args), ms ?? 0)) as unknown as typeof setTimeout
  globalThis.clearTimeout = ((h: unknown) => clock.clearTimeout(h)) as unknown as typeof clearTimeout
  Date.now = () => clock.now()
  try {
    return await fn(clock)
  } finally {
    globalThis.setTimeout = savedSet
    globalThis.clearTimeout = savedClear
    Date.now = savedNow
  }
}

const BASE = 'https://site.example.test/playground.html'
const PRIMARY = playEndpoints('https://play.example.test/api/run', BASE)
const NODE_A = playEndpoints('https://a.example.test/api/run', BASE)
const NODE_B = playEndpoints('https://b.example.test/api/run', BASE)

export async function routeWiringTests(expect: Expect): Promise<number> {
  let fails = 0
  const t: Expect = (name, got, want) => {
    if (JSON.stringify(got) !== JSON.stringify(want)) fails++
    expect(name, got, want)
  }

  // R1: Single-endpoint regression: synchronous start, 1 socket to primary, 1 health fetch.
  {
    const sockets: FakeSocket[] = []
    const healthCalls: string[] = []
    const versionSeen: [string, string, boolean][] = []
    const route = new PlayRoute({ primary: PRIMARY, candidates: [] })
    const lsp = new DawnLspClient(
      route.endpoints.lsp,
      (url, proto) => {
        const s = new FakeSocket(url, proto)
        sockets.push(s)
        return s
      },
      () => 0,
    )
    wireRouteToLsp(
      route,
      lsp,
      'pub fn main() -> Unit = ()',
      (host, ver, skew) => versionSeen.push([host, ver, skew]),
      async (url) => {
        healthCalls.push(url)
        return jsonResp(200, { ok: true, version: '0.107.0' })
      },
    )
    // Must be synchronous: status is already `connecting` and socket is already opened before any microtask.
    const syncStatus = lsp.status
    const syncSockets = sockets.length
    await flushMicrotasks()
    t('R1: single-endpoint starts LSP synchronously without startWhen and fetches health once', [
      route.multi,
      syncStatus,
      syncSockets,
      sockets[0]?.targetUrl,
      healthCalls,
      versionSeen,
    ], [
      false,
      'connecting',
      1,
      PRIMARY.lsp,
      [PRIMARY.health],
      [['play.example.test', '0.107.0', false]],
    ])
    lsp.stop()
  }

  // R11: Clicking Run twice while race is in flight posts once to the winner after resolution.
  {
    const clock = new FakeClock()
    const storage = new MemoryStorage()
    const pendingHealth = new Map<string, (r: Response) => void>()
    const route = new PlayRoute({
      primary: PRIMARY,
      candidates: [NODE_A, NODE_B],
      expectedVersion: '0.107.0',
      deps: {
        fetch: (url) => new Promise<Response>((resolve) => { pendingHealth.set(url, resolve) }),
        clock,
        storage,
        log: () => {},
      },
    })
    const posts: { url: string; at: number }[] = []
    let running = false
    const clickRun = async () => {
      if (running) return
      running = true
      try {
        await runWithFailover(route, 'pub fn main() -> Unit = ()', async (url) => {
          posts.push({ url, at: clock.now() })
          return jsonResp(200, { ok: true, phase: 'run', output: 'ok\n' })
        })
      } finally {
        running = false
      }
    }
    const p1 = clickRun()
    const p2 = clickRun()
    await flushMicrotasks()
    const postsBeforeResolve = posts.length
    await clock.advance(30)
    const resolvedAt = clock.now()
    pendingHealth.get(NODE_B.health)!(jsonResp(200, { ok: true, version: '0.107.0' }))
    await Promise.all([p1, p2])
    t('R11: clicking Run twice during race sends one POST to winner after race settles', [
      postsBeforeResolve,
      posts.length,
      posts[0]?.url,
      posts[0]?.at === resolvedAt,
    ], [0, 1, NODE_B.run, true])
  }

  // R12: During health race, LSP enters `connecting` synchronously and dawnDiagnostics fires 0 /api/check requests.
  {
    const savedFetch = globalThis.fetch
    try {
      await withFakeGlobalTimers(async (clock) => {
        const storage = new MemoryStorage()
        const pendingHealth = new Map<string, (r: Response) => void>()
        const route = new PlayRoute({
          primary: PRIMARY,
          candidates: [NODE_A, NODE_B],
          expectedVersion: '0.107.0',
          deps: {
            fetch: (url) => new Promise<Response>((resolve) => { pendingHealth.set(url, resolve) }),
            clock,
            storage,
            log: () => {},
          },
        })
        const checkCalls: string[] = []
        globalThis.fetch = (async (url: string) => {
          checkCalls.push(url)
          return jsonResp(200, { ok: true, phase: 'check' })
        }) as typeof fetch
        const sockets: FakeSocket[] = []
        const lsp = new DawnLspClient(
          route.endpoints.lsp,
          (url, proto) => {
            const s = new FakeSocket(url, proto)
            sockets.push(s)
            return s
          },
          () => 0,
        )
        const fakeView = {
          state: EditorState.create({ doc: 'pub fn main() -> Unit = ()' }),
          dispatch() {},
        } as unknown as EditorView
        const diagPlugin = dawnDiagnostics(() => route.endpoints.check, lsp).create(fakeView)
        wireRouteToLsp(route, lsp, 'pub fn main() -> Unit = ()', () => {}, async () => jsonResp(500, {}))
        const statusDuringRace = lsp.status
        await clock.advance(500)
        const checksDuringRace = checkCalls.length
        pendingHealth.get(NODE_B.health)!(jsonResp(200, { ok: true, version: '0.107.0' }))
        await flushMicrotasks()
        t('R12: LSP stays connecting during health race and triggers zero /api/check calls', [
          statusDuringRace,
          checksDuringRace,
          sockets.map((s) => s.targetUrl),
        ], ['connecting', 0, [NODE_B.lsp]])
        diagPlugin.destroy?.()
        lsp.stop()
      })
    } finally {
      globalThis.fetch = savedFetch
    }
  }

  // R13: Run failover on TypeError retries once on B (2 POSTs); 429 and 500 do NOT switch (1 POST each);
  // double failure does not retry infinitely (bounded at 2 POSTs).
  {
    const mkRoute = async () => {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: {
          fetch: async (url) => {
            if (url === NODE_A.health) return jsonResp(200, { ok: true, version: '0.107.0' })
            if (url === NODE_B.health) return jsonResp(200, { ok: true, version: '0.107.0' })
            return jsonResp(503, {})
          },
          clock,
          storage,
          log: () => {},
        },
      })
      await route.ready
      return route
    }

    // TypeError on A -> switch to B, retry once -> 2 POSTs total.
    const rNet = await mkRoute()
    const netUrls: string[] = []
    const resNet = await runWithFailover(rNet, 'code', async (url) => {
      netUrls.push(url)
      if (url === NODE_A.run) throw new TypeError('Failed to fetch')
      return jsonResp(200, { ok: true, phase: 'run', output: 'from B\n' })
    })
    t('R13a: TypeError on A switches to B and retries once', [
      netUrls,
      rNet.switchCount,
      (await resNet.json()).output,
    ], [[NODE_A.run, NODE_B.run], 1, 'from B\n'])

    // 429 on A -> no switch, 1 POST.
    const r429 = await mkRoute()
    const urls429: string[] = []
    const res429 = await runWithFailover(r429, 'code', async (url) => {
      urls429.push(url)
      return jsonResp(429, { ok: false })
    })
    t('R13b: 429 does not switch and sends 1 POST', [urls429, r429.switchCount, res429.status], [
      [NODE_A.run], 0, 429,
    ])

    // 500 on A -> no switch, 1 POST.
    const r500 = await mkRoute()
    const urls500: string[] = []
    const res500 = await runWithFailover(r500, 'code', async (url) => {
      urls500.push(url)
      return jsonResp(500, { ok: false })
    })
    t('R13c: 500 does not switch and sends 1 POST', [urls500, r500.switchCount, res500.status], [
      [NODE_A.run], 0, 500,
    ])

    // A fails AND B fails -> retries at most once (2 POSTs total, throws B's error).
    const rBoth = await mkRoute()
    const urlsBoth: string[] = []
    let caught = false
    try {
      await runWithFailover(rBoth, 'code', async (url) => {
        urlsBoth.push(url)
        throw new TypeError('down')
      })
    } catch {
      caught = true
    }
    t('R13d: retry is bounded to once even when replacement also fails', [
      urlsBoth,
      caught,
    ], [[NODE_A.run, NODE_B.run], true])
  }

  // R14: No mixed routing: LSP give-up on A switches LSP, check, compile, and run all to B.
  {
    const { document, window } = parseHTML('<!doctype html><html><body></body></html>')
    const savedDoc = globalThis.document
    const savedWin = globalThis.window
    const savedFetch = globalThis.fetch
    Object.assign(globalThis, { document, window })
    try {
      await withFakeGlobalTimers(async (clock) => {
        const storage = new MemoryStorage()
        const route = new PlayRoute({
          primary: PRIMARY,
          candidates: [NODE_A, NODE_B],
          expectedVersion: '0.107.0',
          deps: {
            fetch: async (url) => jsonResp(200, { ok: true, version: '0.107.0', build: url }),
            clock,
            storage,
            log: () => {},
          },
        })
        const sockets: FakeSocket[] = []
        const lsp = new DawnLspClient(
          route.endpoints.lsp,
          (url, proto) => {
            const s = new FakeSocket(url, proto)
            sockets.push(s)
            return s
          },
          () => 10,
        )
        wireRouteToLsp(route, lsp, 'pub fn main() -> Unit = ()', () => {}, async () => jsonResp(200, { ok: true, version: '0.107.0' }))
        await route.ready
        await flushMicrotasks()
        // Fail A twice (initial + 1 retry) to trigger onGiveUp -> switch to B.
        sockets[0].fail()
        await clock.advance(20)
        sockets[1].fail()
        await flushMicrotasks()

        const seenCompile: string[] = []
        globalThis.fetch = (async (url: string) => {
          seenCompile.push(url)
          return jsonResp(200, { ok: true, phase: 'compile-view', target: 'c', build: 'b1:000000000000', cached: false, ms: 1, src: { first: 1, last: 1 }, calls: [], calls_total: 0, calls_truncated: false, pane: { kind: 'c', text: [''], total: 1, shown: 1, truncated: false, outs: [] }, gaps: { count: 0, first: [] } })
        }) as typeof fetch
        const pane = new ComparePane({
          endpoint: async () => (await route.ready, route.endpoints.compile),
          onConnectionFailure: async () => (await route.fail('compile')) !== null,
          code: () => 'pub fn main() -> Unit = ()',
          opened() {},
          calls() {},
          picked() {},
        })
        pane.open('c')
        await flushMicrotasks()

        t('R14: after LSP switches A -> B, LSP, run, check, and compile all point at B', [
          lsp.url,
          route.endpoints.run,
          route.endpoints.check,
          seenCompile,
        ], [NODE_B.lsp, NODE_B.run, NODE_B.check, [NODE_B.compile]])
        lsp.stop()
      })
    } finally {
      Object.assign(globalThis, { document: savedDoc, window: savedWin, fetch: savedFetch })
    }
  }

  // R15: Anti-ping-pong: A and B both pass health and fail LSP -> 4 sockets total (2 on A, 2 on B),
  // 1 switch, settles in fallback with /api/check going to B.
  {
    const savedFetch = globalThis.fetch
    try {
      await withFakeGlobalTimers(async (clock) => {
        const storage = new MemoryStorage()
        const route = new PlayRoute({
          primary: PRIMARY,
          candidates: [NODE_A, NODE_B],
          expectedVersion: '0.107.0',
          deps: {
            fetch: async () => jsonResp(200, { ok: true, version: '0.107.0' }),
            clock,
            storage,
            log: () => {},
          },
        })
        const checkCalls: string[] = []
        globalThis.fetch = (async (url: string) => {
          checkCalls.push(url)
          return jsonResp(200, { ok: true, phase: 'check' })
        }) as typeof fetch
        const sockets: FakeSocket[] = []
        const lsp = new DawnLspClient(
          route.endpoints.lsp,
          (url, proto) => {
            const s = new FakeSocket(url, proto)
            sockets.push(s)
            return s
          },
          () => 10,
        )
        const fakeView = {
          state: EditorState.create({ doc: 'pub fn main() -> Unit = ()' }),
          dispatch() {},
        } as unknown as EditorView
        const diagPlugin = dawnDiagnostics(() => route.endpoints.check, lsp).create(fakeView)
        wireRouteToLsp(route, lsp, 'pub fn main() -> Unit = ()', () => {}, async () => jsonResp(200, { ok: true, version: '0.107.0' }))
        await route.ready
        await flushMicrotasks()

        // A socket 1 & 2 fail -> switch to B.
        sockets[0].fail()
        await clock.advance(20)
        sockets[1].fail()
        await flushMicrotasks()
        // B socket 3 & 4 fail -> no remaining candidate -> fallback with check on B.
        sockets[2].fail()
        await clock.advance(20)
        sockets[3].fail()
        await clock.advance(50)

        t('R15: both LSPs broken stops at 4 sockets, 1 switch, fallback check on B', [
          sockets.map((s) => s.targetUrl),
          route.switchCount,
          lsp.status,
          checkCalls.at(-1),
        ], [
          [NODE_A.lsp, NODE_A.lsp, NODE_B.lsp, NODE_B.lsp],
          1,
          'fallback',
          NODE_B.check,
        ])
        diagPlugin.destroy?.()
        lsp.stop()
      })
    } finally {
      globalThis.fetch = savedFetch
    }
  }

  // R17: Diagnostics timeout (retry=false) settles in fallback without triggering failover.
  {
    await withFakeGlobalTimers(async (clock) => {
      const storage = new MemoryStorage()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: {
          fetch: async () => jsonResp(200, { ok: true, version: '0.107.0' }),
          clock,
          storage,
          log: () => {},
        },
      })
      const sockets: FakeSocket[] = []
      const giveUps: string[] = []
      const lsp = new DawnLspClient(
        route.endpoints.lsp,
        (url, proto) => {
          const s = new FakeSocket(url, proto)
          sockets.push(s)
          return s
        },
        () => 10,
      )
      lsp.onGiveUp((r) => giveUps.push(r))
      wireRouteToLsp(route, lsp, 'pub fn main() -> Unit = ()', () => {}, async () => jsonResp(200, { ok: true, version: '0.107.0' }))
      await route.ready
      await flushMicrotasks()
      sockets[0].open()
      sockets[0].receive({ id: sockets[0].sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
      await flushMicrotasks()
      // Never send publishDiagnostics -> DIAGNOSTICS_TIMEOUT_MS (3000 ms) fires.
      await clock.advance(3100)
      t('R17: diagnostics timeout falls back without calling onGiveUp or switching', [
        lsp.status,
        giveUps,
        route.switchCount,
        sockets.length,
      ], ['fallback', [], 0, 1])
      lsp.stop()
    })
  }

  // R18: Cold-start initialize answering after 4000 ms succeeds (no false failover under 6000 ms ceiling).
  {
    await withFakeGlobalTimers(async (clock) => {
      const storage = new MemoryStorage()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: {
          fetch: async () => jsonResp(200, { ok: true, version: '0.107.0' }),
          clock,
          storage,
          log: () => {},
        },
      })
      const sockets: FakeSocket[] = []
      const lsp = new DawnLspClient(
        route.endpoints.lsp,
        (url, proto) => {
          const s = new FakeSocket(url, proto)
          sockets.push(s)
          return s
        },
        () => 10,
      )
      wireRouteToLsp(route, lsp, 'pub fn main() -> Unit = ()', () => {}, async () => jsonResp(200, { ok: true, version: '0.107.0' }))
      await route.ready
      await flushMicrotasks()
      sockets[0].open()
      await clock.advance(4000)
      sockets[0].receive({ id: sockets[0].sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
      await flushMicrotasks()
      t('R18: 4000 ms cold-start initialize reaches ready with zero switches', [
        lsp.status,
        route.switchCount,
        sockets.length,
      ], ['ready', 0, 1])
      lsp.stop()
    })
  }

  // R21: Side effect of INITIALIZE_TIMEOUT_MS = 6000: rename now runs up to its own 4000 ms deadline
  // instead of being truncated at 3000 ms by LSPClient.
  {
    await withFakeGlobalTimers(async (clock) => {
      let sock!: FakeSocket
      const lsp = new DawnLspClient(
        NODE_A.lsp,
        (url, proto) => (sock = new FakeSocket(url, proto)),
        () => 10,
      )
      lsp.start('let x = 1')
      sock.open()
      sock.receive({ id: sock.sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
      await flushMicrotasks()
      sock.receive({ method: 'textDocument/publishDiagnostics', params: { uri: DAWN_LSP_URI, version: 1, diagnostics: [] } })
      await flushMicrotasks()

      let outcome = 'pending'
      const req = lsp.rename(4, 'y').then(
        () => { outcome = 'resolved' },
        (err: Error) => { outcome = err.message },
      )
      await flushMicrotasks()
      await clock.advance(3500)
      const at3500 = outcome
      await clock.advance(600)
      await req
      t('R21: rename survives past 3500 ms and times out at its own 4000 ms limit', [
        at3500,
        outcome,
      ], ['pending', 'textDocument/rename timed out'])
      lsp.stop()
    })
  }

  // Cached hit liveness check: one /api/health request to cached node; 503 switches and retargets LSP.
  {
    const clock = new FakeClock()
    const storage = new MemoryStorage()
    storage.setItem('dawn-play-route', JSON.stringify({
      origin: 'https://a.example.test',
      version: '0.107.0',
      at: clock.now() - 10_000,
    }))
    const route = new PlayRoute({
      primary: PRIMARY,
      candidates: [NODE_A, NODE_B],
      expectedVersion: '0.107.0',
      deps: {
        fetch: async (url) => url === NODE_B.health
          ? jsonResp(200, { ok: true, version: '0.107.0' })
          : jsonResp(503, {}),
        clock,
        storage,
        log: () => {},
      },
    })
    const sockets: FakeSocket[] = []
    const lsp = new DawnLspClient(
      route.endpoints.lsp,
      (url, proto) => {
        const s = new FakeSocket(url, proto)
        sockets.push(s)
        return s
      },
      () => 10,
    )
    const healthChecks: string[] = []
    wireRouteToLsp(route, lsp, 'pub fn main() -> Unit = ()', () => {}, async (url) => {
      healthChecks.push(url)
      return jsonResp(503, {})
    })
    await flushMicrotasks()
    t('cached route liveness failure switches to peer and retargets LSP', [
      healthChecks,
      route.current.origin,
      lsp.url,
    ], [[NODE_A.health], 'https://b.example.test', NODE_B.lsp])
    lsp.stop()
  }

  // Manual Compile retries once on connection failure; automatic compile does not retry.
  {
    const { document, window } = parseHTML('<!doctype html><html><body></body></html>')
    const savedDoc = globalThis.document
    const savedWin = globalThis.window
    const savedFetch = globalThis.fetch
    Object.assign(globalThis, { document, window })
    try {
      const mkPaneTest = async (manual: boolean) => {
        const clock = new FakeClock()
        const storage = new MemoryStorage()
        const route = new PlayRoute({
          primary: PRIMARY,
          candidates: [NODE_A, NODE_B],
          expectedVersion: '0.107.0',
          deps: {
            fetch: async () => jsonResp(200, { ok: true, version: '0.107.0' }),
            clock,
            storage,
            log: () => {},
          },
        })
        await route.ready
        const seen: string[] = []
        globalThis.fetch = (async (url: string) => {
          seen.push(url)
          if (url === NODE_A.compile) return jsonResp(503, {})
          return jsonResp(200, { ok: true, phase: 'compile-view', target: 'c', build: 'b1:000000000000', cached: false, ms: 1, src: { first: 1, last: 1 }, calls: [], calls_total: 0, calls_truncated: false, pane: { kind: 'c', text: ['ok'], total: 1, shown: 1, truncated: false, outs: [] }, gaps: { count: 0, first: [] } })
        }) as typeof fetch
        const pane = new ComparePane({
          endpoint: async () => (await route.ready, route.endpoints.compile),
          onConnectionFailure: async () => (await route.fail('compile')) !== null,
          code: () => 'pub fn main() -> Unit = ()',
          opened() {},
          calls() {},
          picked() {},
        })
        ;(pane as unknown as { target: string }).target = 'c'
        await pane.compile(manual)
        return { seen, origin: route.current.origin }
      }
      const man = await mkPaneTest(true)
      const auto = await mkPaneTest(false)
      t('manual Compile retries once on B after 503; automatic compile switches without retrying', [
        man,
        auto,
      ], [
        { seen: [NODE_A.compile, NODE_B.compile], origin: 'https://b.example.test' },
        { seen: [NODE_A.compile], origin: 'https://b.example.test' },
      ])
    } finally {
      Object.assign(globalThis, { document: savedDoc, window: savedWin, fetch: savedFetch })
    }
  }

  return fails
}
