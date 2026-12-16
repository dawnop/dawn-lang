// Offline unit tests for multi-endpoint racing, caching, hold-down and
// single-flight failover (site/play-ui/src/route.ts). Uses a manually driven
// fake clock, deferred fake fetch, and poisoned globalThis.fetch so no real
// network request or real wall-clock timer is ever touched.
import { playEndpoints } from '../src/endpoints'
import {
  DEMOTED_STORAGE_KEY,
  HOLD_DOWN_MS,
  MISMATCH_GRACE_MS,
  PlayRoute,
  RACE_DEADLINE_MS,
  ROUTE_STORAGE_KEY,
  ROUTE_TTL_MS,
  isConnectionError,
  isConnectionHttpStatus,
  parseEndpointList,
  versionBadgeTitle,
  type RouteClock,
} from '../src/route'

type Expect = (name: string, got: unknown, want: unknown) => void

class FakeClock implements RouteClock {
  private time = 1_000_000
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

interface DeferredRequest {
  url: string
  signal?: AbortSignal | null
  resolve(res: Response): void
  reject(err: unknown): void
}

function makeResponse(status: number, body: unknown, rawText = false): Response {
  return {
    status,
    ok: status >= 200 && status < 300,
    json: async () => {
      if (rawText) throw new SyntaxError('not JSON')
      return body
    },
  } as unknown as Response
}

function makeFakeFetch() {
  const requests: DeferredRequest[] = []
  const byUrl = new Map<string, DeferredRequest[]>()
  const fn = (url: string, init: RequestInit): Promise<Response> =>
    new Promise<Response>((resolve, reject) => {
      const req: DeferredRequest = { url, signal: init.signal, resolve, reject }
      requests.push(req)
      const list = byUrl.get(url) ?? []
      list.push(req)
      byUrl.set(url, list)
    })
  const latest = (url: string) => {
    const list = byUrl.get(url)
    return list && list.length > 0 ? list[list.length - 1] : null
  }
  return { fetch: fn, requests, latest }
}

async function flushMicrotasks(): Promise<void> {
  for (let i = 0; i < 12; i++) await Promise.resolve()
}

const BASE = 'https://site.example.test/playground.html'
const PRIMARY = playEndpoints('https://play.example.test/api/run', BASE)
const NODE_A = playEndpoints('https://a.example.test/api/run', BASE)
const NODE_B = playEndpoints('https://b.example.test/api/run', BASE)
const NODE_C = playEndpoints('https://c.example.test/api/run', BASE)
const NODE_D = playEndpoints('https://d.example.test/api/run', BASE)

export async function routeTests(expect: Expect): Promise<number> {
  let fails = 0
  const t: Expect = (name, got, want) => {
    if (JSON.stringify(got) !== JSON.stringify(want)) fails++
    expect(name, got, want)
  }

  // Poison globalThis.fetch so any accidental network call fails loudly.
  const savedFetch = globalThis.fetch
  globalThis.fetch = (() => {
    throw new Error('routeTests must never touch globalThis.fetch')
  }) as typeof fetch

  try {
    // Helper parsing & classification checks.
    t('parseEndpointList parses distinct origins and caps at 4', parseEndpointList(
      'https://a.example.test/api/run https://b.example.test/api/run https://a.example.test/api/run ' +
        'https://c.example.test/api/run https://d.example.test/api/run https://e.example.test/api/run',
      BASE,
    ).map((e) => e.run), [NODE_A.run, NODE_B.run, NODE_C.run, NODE_D.run])
    t('parseEndpointList returns [] for a single endpoint', parseEndpointList(NODE_A.run, BASE), [])
    t('connection HTTP status classification', [
      isConnectionHttpStatus(502),
      isConnectionHttpStatus(503),
      isConnectionHttpStatus(504),
      isConnectionHttpStatus(429),
      isConnectionHttpStatus(413),
      isConnectionHttpStatus(500),
      isConnectionHttpStatus(200),
    ], [true, true, true, false, false, false, false])
    t('connection error ignores AbortError', [
      isConnectionError(new TypeError('network down')),
      isConnectionError(Object.assign(new Error('aborted'), { name: 'AbortError' })),
    ], [true, false])
    t('versionBadgeTitle includes host and skew note only on mismatch', [
      versionBadgeTitle('a.example.test', '0.107.0', '0.107.0'),
      versionBadgeTitle('a.example.test', '0.106.0', '0.107.0'),
      versionBadgeTitle('a.example.test', '0.107.0', ''),
    ], [
      'The compiler release the run service uses (a.example.test)',
      'The compiler release the run service uses (a.example.test). This page was built for Dawn 0.107.0',
      'The compiler release the run service uses (a.example.test)',
    ])

    // R2: Fastest matching wins (A 50 ms, B 10 ms -> B).
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      let resolvedAt = -1
      let winnerOrigin = ''
      void route.ready.then((r) => {
        resolvedAt = clock.now()
        winnerOrigin = r.origin
      })
      const start = clock.now()
      await clock.advance(10)
      fake.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await flushMicrotasks()
      await clock.advance(40)
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await flushMicrotasks()
      t('R2: fastest matching endpoint wins at 10 ms', [winnerOrigin, resolvedAt - start], [
        'https://b.example.test', 10,
      ])
    }

    // R3: Slow endpoint eliminated immediately; loser is aborted.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      const start = clock.now()
      let resolvedAt = -1
      void route.ready.then(() => { resolvedAt = clock.now() })
      await clock.advance(20)
      fake.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const res = await route.ready
      t('R3: resolves at 20 ms without waiting for deadline and aborts slow probe', [
        res.origin,
        resolvedAt - start,
        fake.latest(NODE_A.health)!.signal?.aborted,
      ], ['https://b.example.test', 20, true])
    }

    // R4: All probes time out -> primary, unverified, nothing cached.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      const start = clock.now()
      let resolvedAt = -1
      void route.ready.then(() => { resolvedAt = clock.now() })
      await clock.advance(RACE_DEADLINE_MS)
      const res = await route.ready
      t('R4: all timeout falls back to primary unverified and uncached', [
        res.origin,
        res.verified,
        res.skew,
        resolvedAt - start,
        storage.getItem(ROUTE_STORAGE_KEY),
      ], ['https://play.example.test', false, false, RACE_DEADLINE_MS, null])
    }

    // R5: Version preference: A 10 ms mismatch, B 200 ms match -> B.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      const start = clock.now()
      let resolvedAt = -1
      void route.ready.then(() => { resolvedAt = clock.now() })
      await clock.advance(10)
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.106.0' }))
      await flushMicrotasks()
      await clock.advance(190)
      fake.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const res = await route.ready
      t('R5: slower matching version beats faster mismatched version within grace', [
        res.origin,
        res.skew,
        resolvedAt - start,
        JSON.parse(storage.getItem(ROUTE_STORAGE_KEY)!).origin,
      ], ['https://b.example.test', false, 200, 'https://b.example.test'])
    }

    // R6: Bounded mismatch grace: A 10 ms mismatch, B hangs -> A at 410 ms, skew, uncached.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      const start = clock.now()
      let resolvedAt = -1
      void route.ready.then(() => { resolvedAt = clock.now() })
      await clock.advance(10)
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.106.0' }))
      await flushMicrotasks()
      await clock.advance(MISMATCH_GRACE_MS)
      const res = await route.ready
      t('R6: mismatch grace expires at 410 ms with skew flag and no cache write', [
        res.origin,
        res.verified,
        res.skew,
        resolvedAt - start,
        storage.getItem(ROUTE_STORAGE_KEY),
      ], ['https://a.example.test', true, true, 10 + MISMATCH_GRACE_MS, null])
    }

    // R7: Invalid health payloads are rejected (bare "ok", ok:false, non-JSON, 503, empty version).
    {
      const badReplies: Response[] = [
        makeResponse(200, 'ok', true),
        makeResponse(200, { ok: false, version: '0.107.0' }),
        makeResponse(200, '<html>oops</html>', true),
        makeResponse(503, { ok: true, version: '0.107.0' }),
        makeResponse(200, { ok: true, version: '' }),
      ]
      const accepted: string[] = []
      for (const reply of badReplies) {
        const clock = new FakeClock()
        const storage = new MemoryStorage()
        const fake = makeFakeFetch()
        const route = new PlayRoute({
          primary: PRIMARY,
          candidates: [NODE_A, NODE_B],
          expectedVersion: '0.107.0',
          deps: { fetch: fake.fetch, clock, storage, log: () => {} },
        })
        fake.latest(NODE_A.health)!.resolve(reply)
        await flushMicrotasks()
        fake.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
        const res = await route.ready
        accepted.push(res.origin)
      }
      t('R7: malformed or unhealthy /health replies are all rejected in favor of valid node', accepted, [
        'https://b.example.test',
        'https://b.example.test',
        'https://b.example.test',
        'https://b.example.test',
        'https://b.example.test',
      ])
    }

    // R8: Cache hit within TTL sends zero race probes.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      storage.setItem(ROUTE_STORAGE_KEY, JSON.stringify({
        origin: 'https://b.example.test',
        version: '0.107.0',
        at: clock.now() - 60_000,
      }))
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      const res = await route.ready
      t('R8: valid sessionStorage entry skips racing', [
        res.origin,
        res.verified,
        res.cached,
        fake.requests.length,
      ], ['https://b.example.test', true, true, 0])
    }

    // R9: Cache invalidation on expiry, unknown origin, version mismatch, or hold-down.
    {
      const cases: [string, () => MemoryStorage][] = [
        ['expired', () => {
          const s = new MemoryStorage()
          s.setItem(ROUTE_STORAGE_KEY, JSON.stringify({ origin: 'https://b.example.test', version: '0.107.0', at: 1_000_000 - ROUTE_TTL_MS }))
          return s
        }],
        ['removed origin', () => {
          const s = new MemoryStorage()
          s.setItem(ROUTE_STORAGE_KEY, JSON.stringify({ origin: 'https://gone.example.test', version: '0.107.0', at: 999_000 }))
          return s
        }],
        ['version mismatch', () => {
          const s = new MemoryStorage()
          s.setItem(ROUTE_STORAGE_KEY, JSON.stringify({ origin: 'https://b.example.test', version: '0.106.0', at: 999_000 }))
          return s
        }],
        ['demoted origin', () => {
          const s = new MemoryStorage()
          s.setItem(ROUTE_STORAGE_KEY, JSON.stringify({ origin: 'https://b.example.test', version: '0.107.0', at: 999_000 }))
          s.setItem(DEMOTED_STORAGE_KEY, JSON.stringify({ 'https://b.example.test': 999_500 }))
          return s
        }],
      ]
      for (const [label, mkStorage] of cases) {
        const clock = new FakeClock()
        const storage = mkStorage()
        const fake = makeFakeFetch()
        const route = new PlayRoute({
          primary: PRIMARY,
          candidates: [NODE_A, NODE_B],
          expectedVersion: '0.107.0',
          deps: { fetch: fake.fetch, clock, storage, log: () => {} },
        })
        fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
        const res = await route.ready
        t(`R9: cache invalidated (${label}) triggers fresh race`, [
          res.origin,
          res.cached,
          fake.requests.length > 0,
        ], ['https://a.example.test', false, true])
      }
    }

    // R10: Throwing storage does not break racing.
    {
      const clock = new FakeClock()
      const throwingStorage = {
        getItem() { throw new Error('storage blocked') },
        setItem() { throw new Error('quota exceeded') },
      }
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage: throwingStorage, log: () => {} },
      })
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const res = await route.ready
      t('R10: throwing storage degrades cleanly to uncached race', [res.origin, res.verified], [
        'https://a.example.test', true,
      ])
    }

    // R16: Single-flight concurrent fail('run') + fail('lsp') share one race and one switch.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const logs: unknown[][] = []
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: (...a) => logs.push(a) },
      })
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await route.ready
      const beforeReqs = fake.requests.length

      const pRun = route.fail('run')
      const pLsp = route.fail('lsp')
      await flushMicrotasks()
      fake.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const [r1, r2] = await Promise.all([pRun, pLsp])
      t('R16: concurrent run and lsp failures run one race and one switch', [
        fake.requests.length - beforeReqs,
        route.switchCount,
        r1?.origin,
        r2?.origin,
        logs.length,
      ], [1, 1, 'https://b.example.test', 'https://b.example.test', 1])
    }

    // R15 (route layer): MAX_SWITCHES_PER_LOAD caps switches at 2 even with 4 nodes.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B, NODE_C, NODE_D],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await route.ready
      const s1 = route.fail('run')
      await flushMicrotasks()
      fake.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const r1 = await s1
      const s2 = route.fail('run')
      await flushMicrotasks()
      fake.latest(NODE_C.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const r2 = await s2
      const s3 = await route.fail('run')
      t('R15 (route): switches cap at MAX_SWITCHES_PER_LOAD = 2', [
        r1?.origin,
        r2?.origin,
        s3,
        route.switchCount,
        route.current.origin,
      ], ['https://b.example.test', 'https://c.example.test', null, 2, 'https://c.example.test'])
    }

    // R19: Hold-down survives reload via storage; if all nodes are demoted, all are still raced.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake1 = makeFakeFetch()
      const route1 = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake1.fetch, clock, storage, log: () => {} },
      })
      fake1.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await route1.ready
      const sw = route1.fail('run')
      await flushMicrotasks()
      fake1.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await sw

      // Reload within HOLD_DOWN_MS with route cache cleared: A must not be probed.
      storage.data.delete(ROUTE_STORAGE_KEY)
      const fake2 = makeFakeFetch()
      const route2 = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake2.fetch, clock, storage, log: () => {} },
      })
      fake2.latest(NODE_B.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const res2 = await route2.ready
      t('R19a: demoted origin is excluded across reload', [
        fake2.requests.map((r) => r.url),
        res2.origin,
      ], [
        [NODE_B.health],
        'https://b.example.test',
      ])

      // All candidates demoted: must still race full list rather than stranding the user.
      storage.setItem(DEMOTED_STORAGE_KEY, JSON.stringify({
        'https://a.example.test': clock.now(),
        'https://b.example.test': clock.now(),
      }))
      storage.data.delete(ROUTE_STORAGE_KEY)
      const fake3 = makeFakeFetch()
      const route3 = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake3.fetch, clock, storage, log: () => {} },
      })
      fake3.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const res3 = await route3.ready
      t('R19b: when all origins are in hold-down, racing falls back to full list', [
        fake3.requests.length,
        res3.origin,
      ], [2, 'https://a.example.test'])

      // After HOLD_DOWN_MS expires, A participates again.
      await clock.advance(HOLD_DOWN_MS)
      storage.data.delete(ROUTE_STORAGE_KEY)
      const fake4 = makeFakeFetch()
      const route4 = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake4.fetch, clock, storage, log: () => {} },
      })
      fake4.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      const res4 = await route4.ready
      t('R19c: demoted origin rejoins racing after HOLD_DOWN_MS', [
        fake4.requests.length,
        res4.origin,
      ], [2, 'https://a.example.test'])
    }

    // R20: When remaining candidate fails health, stay on current and keep cache unchanged.
    {
      const clock = new FakeClock()
      const storage = new MemoryStorage()
      const fake = makeFakeFetch()
      const route = new PlayRoute({
        primary: PRIMARY,
        candidates: [NODE_A, NODE_B],
        expectedVersion: '0.107.0',
        deps: { fetch: fake.fetch, clock, storage, log: () => {} },
      })
      fake.latest(NODE_A.health)!.resolve(makeResponse(200, { ok: true, version: '0.107.0' }))
      await route.ready
      const cachedBefore = storage.getItem(ROUTE_STORAGE_KEY)
      const sw = route.fail('run')
      await flushMicrotasks()
      fake.latest(NODE_B.health)!.resolve(makeResponse(503, {}))
      const res = await sw
      t('R20: failing replacement keeps current node and does not alter route cache', [
        res,
        route.current.origin,
        route.switchCount,
        storage.getItem(ROUTE_STORAGE_KEY),
      ], [null, 'https://a.example.test', 0, cachedBefore])
    }
  } finally {
    globalThis.fetch = savedFetch
  }

  return fails
}
