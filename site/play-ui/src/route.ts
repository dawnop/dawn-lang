// Multi-endpoint /api/health racing, sessionStorage caching, and single-flight
// runtime failover for the Playground (docs/play-multi-endpoint-design.md).
//
// Why race only /api/health:
// - Each /api/lsp WebSocket consumes a sandbox process (~90 MiB, or a scarce
//   warm-pool slot), so speculative LSP connections to losing nodes would
//   starve real users.
// - Hedging /api/run would double-execute user programs and amplify 429s under
//   the runner's small concurrency limit.
// - GET /api/health with no custom headers is a CORS simple request (no
//   preflight) and spawns no child process.
//
// Why exact version matching (and never refusing service on mismatch):
// - Rolling deployments and stale CDN HTML create opposite version orderings
//   between page and backend, so semver "newer wins" has no consistent answer.
//   Exact match against data-version is the only rule aligned with the page's
//   bundled samples. Mismatch lowers priority (400 ms grace) rather than
//   refusing service so a deployment order slip does not take the Playground
//   offline.
// - Skewed and unverified results are never written to sessionStorage, so a
//   reload naturally converges onto the matching node once deployment settles.
// - sessionStorage (not localStorage) is used because network location and
//   proxy state are tab-scoped facts.
import { playEndpoints, type PlayEndpoints } from './endpoints'

export const RACE_DEADLINE_MS = 2500
export const MISMATCH_GRACE_MS = 400
export const ROUTE_TTL_MS = 30 * 60 * 1000
export const HOLD_DOWN_MS = 5 * 60 * 1000
export const MAX_SWITCHES_PER_LOAD = 2
export const MAX_ENDPOINTS = 4

export const ROUTE_STORAGE_KEY = 'dawn-play-route'
export const DEMOTED_STORAGE_KEY = 'dawn-play-demoted'

export type RouteHealth = {
  ok: true
  version: string
  build?: string
}

export type RouteResolution = {
  endpoints: PlayEndpoints
  origin: string
  host: string
  verified: boolean
  cached: boolean
  skew: boolean
  health: RouteHealth | null
}

export type RouteFailKind = 'run' | 'check' | 'compile' | 'health' | 'lsp'

export interface RouteClock {
  now(): number
  setTimeout(fn: () => void, ms: number): unknown
  clearTimeout(handle: unknown): void
}

export interface RouteDeps {
  fetch: (url: string, init: RequestInit) => Promise<Response>
  clock: RouteClock
  storage: Pick<Storage, 'getItem' | 'setItem'> | null
  log?: (...args: unknown[]) => void
}

export interface PlayRouteOptions {
  primary: PlayEndpoints
  candidates: PlayEndpoints[]
  expectedVersion?: string
  deps?: Partial<RouteDeps>
}

interface StoredRoute {
  origin: string
  version: string
  at: number
}

interface RaceWinner {
  candidate: PlayEndpoints
  health: RouteHealth
  skew: boolean
}

export function originOf(url: string): string {
  return new URL(url).origin
}

export function hostOf(url: string): string {
  return new URL(url).host
}

// Only gateway/transport statuses trigger failover. 429 is a node's capacity
// signal (switching would bypass rate limiting), and 413/500 are request or
// program failures that another node would repeat.
export function isConnectionHttpStatus(status: number): boolean {
  return status === 502 || status === 503 || status === 504
}

// Fetch throws TypeError on network failures and AbortError when intentionally
// cancelled; only non-abort errors indicate a connection failure.
export function isConnectionError(err: unknown): boolean {
  if (err != null && typeof err === 'object' && (err as { name?: unknown }).name === 'AbortError') {
    return false
  }
  return true
}

export function parseHealthPayload(value: unknown): RouteHealth | null {
  if (value == null || typeof value !== 'object' || Array.isArray(value)) return null
  const rec = value as Record<string, unknown>
  if (rec.ok !== true || typeof rec.version !== 'string' || rec.version === '') return null
  return typeof rec.build === 'string'
    ? { ok: true, version: rec.version, build: rec.build }
    : { ok: true, version: rec.version }
}

// Parse space-separated run URLs from data-endpoints. Returns [] unless at
// least two distinct origins are present (single-endpoint pages keep the
// original synchronous startup path).
export function parseEndpointList(raw: string | undefined, baseHref: string): PlayEndpoints[] {
  if (!raw) return []
  const out: PlayEndpoints[] = []
  const seen = new Set<string>()
  for (const part of raw.trim().split(/\s+/)) {
    if (!part) continue
    let eps: PlayEndpoints
    try {
      eps = playEndpoints(part, baseHref)
    } catch {
      continue
    }
    const origin = originOf(eps.run)
    if (seen.has(origin)) continue
    seen.add(origin)
    out.push(eps)
    if (out.length >= MAX_ENDPOINTS) break
  }
  return out.length >= 2 ? out : []
}

// Build the tooltip for the existing Dawn x.y.z toolbar badge without adding
// new visible chrome.
export function versionBadgeTitle(
  host: string,
  nodeVersion: string,
  pageVersion: string,
): string {
  const base = host
    ? `The compiler release the run service uses (${host})`
    : 'The compiler release the run service uses'
  if (pageVersion && nodeVersion && nodeVersion !== pageVersion) {
    return `${base}. This page was built for Dawn ${pageVersion}`
  }
  return base
}

function defaultStorage(): Pick<Storage, 'getItem' | 'setItem'> | null {
  try {
    return typeof sessionStorage !== 'undefined' ? sessionStorage : null
  } catch {
    return null
  }
}

function defaultDeps(partial?: Partial<RouteDeps>): Required<RouteDeps> {
  return {
    fetch: partial?.fetch ?? ((url, init) => globalThis.fetch(url, init)),
    clock: partial?.clock ?? {
      now: () => Date.now(),
      setTimeout: (fn, ms) => globalThis.setTimeout(fn, ms),
      clearTimeout: (h) => globalThis.clearTimeout(h as ReturnType<typeof setTimeout>),
    },
    storage: partial && 'storage' in partial ? (partial.storage ?? null) : defaultStorage(),
    log: partial?.log ?? ((...args) => console.info(...args)),
  }
}

function readStoredRoute(storage: Pick<Storage, 'getItem' | 'setItem'> | null, now: number): StoredRoute | null {
  if (!storage) return null
  try {
    const raw = storage.getItem(ROUTE_STORAGE_KEY)
    if (!raw) return null
    const parsed = JSON.parse(raw) as Partial<StoredRoute>
    if (
      typeof parsed.origin !== 'string' ||
      typeof parsed.version !== 'string' ||
      typeof parsed.at !== 'number'
    ) {
      return null
    }
    if (now - parsed.at < 0 || now - parsed.at >= ROUTE_TTL_MS) return null
    return { origin: parsed.origin, version: parsed.version, at: parsed.at }
  } catch {
    return null
  }
}

function writeStoredRoute(
  storage: Pick<Storage, 'getItem' | 'setItem'> | null,
  origin: string,
  version: string,
  now: number,
): void {
  if (!storage) return
  try {
    storage.setItem(ROUTE_STORAGE_KEY, JSON.stringify({ origin, version, at: now }))
  } catch {
    // Private windows or blocked storage degrade cleanly to uncached racing.
  }
}

function readStoredDemoted(
  storage: Pick<Storage, 'getItem' | 'setItem'> | null,
  now: number,
): Record<string, number> {
  if (!storage) return {}
  try {
    const raw = storage.getItem(DEMOTED_STORAGE_KEY)
    if (!raw) return {}
    const parsed = JSON.parse(raw) as Record<string, unknown>
    if (parsed == null || typeof parsed !== 'object' || Array.isArray(parsed)) return {}
    const active: Record<string, number> = {}
    for (const [origin, at] of Object.entries(parsed)) {
      if (typeof at === 'number' && now - at >= 0 && now - at < HOLD_DOWN_MS) {
        active[origin] = at
      }
    }
    return active
  } catch {
    return {}
  }
}

function writeStoredDemoted(
  storage: Pick<Storage, 'getItem' | 'setItem'> | null,
  origin: string,
  now: number,
): void {
  if (!storage) return
  try {
    const active = readStoredDemoted(storage, now)
    active[origin] = now
    storage.setItem(DEMOTED_STORAGE_KEY, JSON.stringify(active))
  } catch {
    // Storage unavailable: current load still tracks hold-down in memory.
  }
}

function raceHealth(
  candidates: PlayEndpoints[],
  expectedVersion: string,
  deps: Required<RouteDeps>,
): Promise<RaceWinner | null> {
  if (candidates.length === 0) return Promise.resolve(null)
  return new Promise((resolve) => {
    const controllers = candidates.map(() => new AbortController())
    let settled = false
    let pending = candidates.length
    let firstMismatch: { candidate: PlayEndpoints; health: RouteHealth } | null = null
    let graceTimer: unknown = null
    let deadlineTimer: unknown = null

    const finish = (winner: RaceWinner | null) => {
      if (settled) return
      settled = true
      if (deadlineTimer != null) deps.clock.clearTimeout(deadlineTimer)
      if (graceTimer != null) deps.clock.clearTimeout(graceTimer)
      deadlineTimer = null
      graceTimer = null
      for (const ctl of controllers) {
        try {
          ctl.abort()
        } catch {
          // Ignore abort errors on already-completed requests.
        }
      }
      resolve(winner)
    }

    const onProbeDone = () => {
      pending--
      if (pending <= 0 && !settled) {
        finish(
          firstMismatch
            ? { candidate: firstMismatch.candidate, health: firstMismatch.health, skew: true }
            : null,
        )
      }
    }

    deadlineTimer = deps.clock.setTimeout(() => {
      finish(
        firstMismatch
          ? { candidate: firstMismatch.candidate, health: firstMismatch.health, skew: true }
          : null,
      )
    }, RACE_DEADLINE_MS)

    candidates.forEach((candidate, idx) => {
      let req: Promise<Response>
      try {
        req = deps.fetch(candidate.health, {
          cache: 'no-store',
          credentials: 'omit',
          signal: controllers[idx].signal,
        })
      } catch (err) {
        req = Promise.reject(err)
      }
      req
        .then(async (res) => {
          if (settled) return
          if (res.status !== 200) {
            onProbeDone()
            return
          }
          let body: unknown
          try {
            body = await res.json()
          } catch {
            onProbeDone()
            return
          }
          if (settled) return
          const health = parseHealthPayload(body)
          if (!health) {
            onProbeDone()
            return
          }
          const matched = expectedVersion === '' || health.version === expectedVersion
          if (matched) {
            finish({ candidate, health, skew: false })
            return
          }
          if (!firstMismatch) {
            firstMismatch = { candidate, health }
            graceTimer = deps.clock.setTimeout(() => {
              finish({
                candidate: firstMismatch!.candidate,
                health: firstMismatch!.health,
                skew: true,
              })
            }, MISMATCH_GRACE_MS)
          }
          onProbeDone()
        })
        .catch(() => {
          if (!settled) onProbeDone()
        })
    })
  })
}

export class PlayRoute {
  readonly primary: PlayEndpoints
  readonly candidates: PlayEndpoints[]
  readonly expectedVersion: string
  readonly multi: boolean
  readonly ready: Promise<RouteResolution>

  private readonly deps: Required<RouteDeps>
  private currentValue: RouteResolution
  private switches = 0
  private inflightFail: Promise<RouteResolution | null> | null = null
  private readonly localDemoted = new Map<string, number>()
  private readonly listeners = new Set<(res: RouteResolution) => void>()

  constructor(options: PlayRouteOptions) {
    this.primary = options.primary
    this.candidates = options.candidates.slice(0, MAX_ENDPOINTS)
    this.expectedVersion = options.expectedVersion ?? ''
    this.multi = this.candidates.length >= 2
    this.deps = defaultDeps(options.deps)
    this.currentValue = {
      endpoints: this.primary,
      origin: originOf(this.primary.run),
      host: hostOf(this.primary.run),
      verified: false,
      cached: false,
      skew: false,
      health: null,
    }
    this.ready = this.multi ? this.resolveInitial() : Promise.resolve(this.currentValue)
  }

  get current(): RouteResolution {
    return this.currentValue
  }

  get endpoints(): PlayEndpoints {
    return this.currentValue.endpoints
  }

  get switchCount(): number {
    return this.switches
  }

  onChange(listener: (res: RouteResolution) => void): () => void {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  // Single-flight failover: concurrent connection failures share one race and
  // at most one switch.
  fail(kind: RouteFailKind): Promise<RouteResolution | null> {
    if (!this.multi) return Promise.resolve(null)
    if (this.inflightFail) return this.inflightFail
    const task = this.runFail(kind).finally(() => {
      if (this.inflightFail === task) this.inflightFail = null
    })
    this.inflightFail = task
    return task
  }

  private isOriginDemoted(origin: string, now: number): boolean {
    const localAt = this.localDemoted.get(origin)
    if (localAt != null && now - localAt >= 0 && now - localAt < HOLD_DOWN_MS) return true
    const stored = readStoredDemoted(this.deps.storage, now)
    return stored[origin] != null
  }

  private demoteOrigin(origin: string, now: number): void {
    this.localDemoted.set(origin, now)
    writeStoredDemoted(this.deps.storage, origin, now)
  }

  private async resolveInitial(): Promise<RouteResolution> {
    const now = this.deps.clock.now()
    const cached = readStoredRoute(this.deps.storage, now)
    if (cached) {
      const match = this.candidates.find((c) => originOf(c.run) === cached.origin)
      const versionOk = this.expectedVersion === '' || cached.version === this.expectedVersion
      if (match && versionOk && !this.isOriginDemoted(cached.origin, now)) {
        const hit: RouteResolution = {
          endpoints: match,
          origin: cached.origin,
          host: hostOf(match.run),
          verified: true,
          cached: true,
          skew: false,
          health: null,
        }
        this.currentValue = hit
        return hit
      }
    }

    const active = this.candidates.filter((c) => !this.isOriginDemoted(originOf(c.run), now))
    const pool = active.length > 0 ? active : this.candidates
    const winner = await raceHealth(pool, this.expectedVersion, this.deps)
    if (winner) {
      const origin = originOf(winner.candidate.run)
      const resolved: RouteResolution = {
        endpoints: winner.candidate,
        origin,
        host: hostOf(winner.candidate.run),
        verified: true,
        cached: false,
        skew: winner.skew,
        health: winner.health,
      }
      if (!winner.skew) {
        writeStoredRoute(this.deps.storage, origin, winner.health.version, this.deps.clock.now())
      }
      this.currentValue = resolved
      return resolved
    }

    const fallback: RouteResolution = {
      endpoints: this.primary,
      origin: originOf(this.primary.run),
      host: hostOf(this.primary.run),
      verified: false,
      cached: false,
      skew: false,
      health: null,
    }
    this.currentValue = fallback
    return fallback
  }

  private async runFail(_kind: RouteFailKind): Promise<RouteResolution | null> {
    await this.ready
    const now = this.deps.clock.now()
    const failedOrigin = this.currentValue.origin
    this.demoteOrigin(failedOrigin, now)
    if (this.switches >= MAX_SWITCHES_PER_LOAD) return null

    const pool = this.candidates.filter((c) => {
      const origin = originOf(c.run)
      return origin !== failedOrigin && !this.isOriginDemoted(origin, now)
    })
    if (pool.length === 0) return null

    const winner = await raceHealth(pool, this.expectedVersion, this.deps)
    if (!winner) return null

    this.switches++
    const origin = originOf(winner.candidate.run)
    const next: RouteResolution = {
      endpoints: winner.candidate,
      origin,
      host: hostOf(winner.candidate.run),
      verified: true,
      cached: false,
      skew: winner.skew,
      health: winner.health,
    }
    if (!winner.skew) {
      writeStoredRoute(this.deps.storage, origin, winner.health.version, this.deps.clock.now())
    }
    this.currentValue = next
    for (const listener of this.listeners) listener(next)
    this.deps.log('playground: switched to', origin)
    return next
  }
}
