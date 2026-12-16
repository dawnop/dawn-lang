// Wiring between PlayRoute, DawnLspClient, and the Playground HTTP actions
// (docs/play-multi-endpoint-design.md).
//
// Kept separate from main.ts (which imports CSS and mounts on DOM load) so the
// exact production Run failover, LSP retargeting, and single-endpoint startup
// paths can run directly in Node offline self-tests.
import type { DawnLspClient } from './lsp'
import {
  isConnectionError,
  isConnectionHttpStatus,
  parseHealthPayload,
  type PlayRoute,
} from './route'

export type VersionCallback = (host: string, version: string, skew: boolean) => void

export type FetchLike = (url: string, init?: RequestInit) => Promise<Response>

// Execute one Playground Run POST with at most one automatic retry on a
// replacement node when the first attempt hits a connection-class failure.
// Never switches on 429, 413, 500, or application responses.
export async function runWithFailover(
  route: PlayRoute,
  code: string,
  fetchFn: FetchLike = (url, init) => globalThis.fetch(url, init),
): Promise<Response> {
  await route.ready
  const post = (url: string) =>
    fetchFn(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code }),
    })

  let firstRes: Response | null = null
  let firstErr: unknown = null
  let hasErr = false
  let connFailed = false
  try {
    firstRes = await post(route.endpoints.run)
    if (isConnectionHttpStatus(firstRes.status)) connFailed = true
  } catch (err) {
    firstErr = err
    hasErr = true
    if (isConnectionError(err)) connFailed = true
  }

  if (connFailed && route.multi) {
    const switched = await route.fail('run')
    if (switched) {
      return post(switched.endpoints.run)
    }
  }

  if (hasErr) throw firstErr
  return firstRes!
}

// Connect PlayRoute to DawnLspClient and the version badge.
//
// Single-endpoint pages (`!route.multi`) invoke `lsp.start(initialCode)`
// synchronously and issue one /api/health fetch, preserving exact pre-routing
// timing and behavior (R1). Multi-endpoint pages enter `connecting`
// synchronously via `startWhen` so `/api/check` never fires while the health
// race is still running (R12), reuse the winning health reply for the badge,
// verify cached hits with one health request, and wire LSP give-up to
// single-flight failover with unified retargeting (R14, R15).
export function wireRouteToLsp(
  route: PlayRoute,
  lsp: DawnLspClient,
  initialCode: string,
  onVersion: VersionCallback,
  fetchFn: FetchLike = (url, init) => globalThis.fetch(url, init),
): () => void {
  if (!route.multi) {
    lsp.start(initialCode)
    fetchFn(route.endpoints.health)
      .then((res) => (res.ok ? res.json() : null))
      .then((body: unknown) => {
        const h = parseHealthPayload(body)
        if (h) {
          onVersion(
            route.current.host,
            h.version,
            route.expectedVersion !== '' && h.version !== route.expectedVersion,
          )
        }
      })
      .catch(() => {
        // Older runner or unreachable service: silent on load, reported on Run.
      })
    return () => {}
  }

  const offChange = route.onChange((res) => {
    lsp.retarget(res.endpoints.lsp)
    if (res.health) onVersion(res.host, res.health.version, res.skew)
  })
  const offGiveUp = lsp.onGiveUp(() => {
    void route.fail('lsp')
  })

  lsp.startWhen(route.ready.then((r) => r.endpoints.lsp), initialCode)

  void route.ready.then((res) => {
    if (res.health) {
      onVersion(res.host, res.health.version, res.skew)
      return
    }
    if (!res.cached) return
    // Cached hit skipped racing; issue one /api/health request for both the
    // version badge and liveness verification.
    fetchFn(res.endpoints.health, { cache: 'no-store', credentials: 'omit' })
      .then(async (resp) => {
        if (isConnectionHttpStatus(resp.status)) {
          void route.fail('health')
          return
        }
        if (resp.status !== 200) return
        const h = parseHealthPayload(await resp.json())
        if (h) {
          onVersion(
            res.host,
            h.version,
            route.expectedVersion !== '' && h.version !== route.expectedVersion,
          )
        }
      })
      .catch((err) => {
        if (isConnectionError(err)) void route.fail('health')
      })
  })

  return () => {
    offChange()
    offGiveUp()
  }
}
