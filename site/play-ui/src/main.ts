import { documentedCompletionSource } from './doc-render'
// Entry: build the Playground UI inside #dawn-playground — a VS Code-style
// full-viewport IDE: an explorer sidebar listing the sample programs as files,
// and an editor column (toolbar, line-numbered CodeMirror, console panel that
// slides in under the editor after a run).
//
// Edits survive a reload through localStorage, not the URL: the hash is only
// written on Run and Share, so it cannot be the draft store, and a draft is a
// fact about this browser, not something to put in a link. A shared link still
// wins over the draft, since following one is asking for that code.
import { EditorView, keymap, lineNumbers, highlightActiveLine, highlightActiveLineGutter } from '@codemirror/view'
import { EditorState } from '@codemirror/state'
import { defaultKeymap, history, historyKeymap, indentWithTab } from '@codemirror/commands'
import { closeBrackets, completionKeymap, acceptCompletion } from '@codemirror/autocomplete'
import { bracketMatching, indentOnInput } from '@codemirror/language'
import { lintGutter } from '@codemirror/lint'
import { dawn, dawnCompletions, loadBuiltins, staticCompletions } from './dawn-lang'
import { dawnDiagnostics, errorLens } from './lint'
import {
  DawnLspClient,
  goToLspDefinition,
  lspCompletionSource,
  lspDefinition,
  lspHover,
  lspInlayHints,
  lspReferences,
  lspRename,
  lspSemanticTokens,
  lspSignatureHelp,
  prefetchWhenOffline,
} from './lsp'
import { callMarks, pickCall, rangesOf, setCalls } from './call-marks'
import { ComparePane } from './compile-view'
import { sampleOfSearch, targetOfSearch, withView, type Target } from './compile-state'
import { playEndpoints } from './endpoints'
import { PlayRoute, parseEndpointList, versionBadgeTitle } from './route'
import { runWithFailover, wireRouteToLsp } from './route-wiring'
import { Splitter, applyBasis, defaultStore, type Axis, type Mode } from './panes'
import { SAMPLES } from './samples'
import { digest, resolveDraft, type Draft } from './draft'
import './playground.css'

// base64 <-> UTF-8, for sharing code in the URL hash.
function encodeShare(code: string): string {
  return btoa(unescape(encodeURIComponent(code)))
}
function decodeShare(hash: string): string | null {
  try {
    return decodeURIComponent(escape(atob(hash)))
  } catch {
    return null
  }
}

function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  cls?: string,
  text?: string,
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag)
  if (cls) node.className = cls
  if (text) node.textContent = text
  return node
}

// The run service's limits, as playground/src/play/config.dawn and main.dawn
// set them (run and compile budgets, MAX_BODY, OUTPUT_LIMIT, MAX_CONCURRENT).
// Copied rather than fetched: they change with a deploy of that service, and a
// stale line here costs a reader less than another request on every load.
// Shown in the output header's "?" popover, not on a row of its own.
const LIMITS =
  'Limits: 10 s to run, 30 s to compile, 64 KiB of source and of output, ' +
  '2 programs at a time. Runs on the JVM; there is no stdin.'

// On anything but a Mac the shortcut is Ctrl. Same test as the site's search
// button (site/assets/search.js), copied so this bundle has no dependency on
// that file.
const isMac = /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent)

const DRAFT_KEY = 'dawn-playground-draft'

// Storage can be missing or throw (private windows, blocked site data), and a
// draft is a convenience: every failure reads as "no draft".
function loadDraft(): Draft | null {
  try {
    const raw = localStorage.getItem(DRAFT_KEY)
    if (!raw) return null
    const d = JSON.parse(raw) as Partial<Draft>
    if (typeof d.code !== 'string' || typeof d.file !== 'number') return null
    return {
      file: d.file,
      code: d.code,
      base: typeof d.base === 'string' ? d.base : '',
      ...(typeof d.src === 'string' ? { src: d.src } : {}),
    }
  } catch {
    return null
  }
}
function saveDraft(d: Draft) {
  try {
    localStorage.setItem(DRAFT_KEY, JSON.stringify(d))
  } catch {
    // quota or blocked storage: the editor keeps working without a draft
  }
}

interface RunResponse {
  ok: boolean
  phase: 'run' | 'compile' | 'timeout' | 'error'
  output: string
  exit?: number
  truncated?: boolean
  ms?: number
}

function mount(root: HTMLElement) {
  // The service URL is the page's to say (gen/pages.play_endpoint), relative
  // or on another origin; the bundle has no default of its own to drift.
  // Optional data-endpoints enables multi-endpoint /api/health racing and
  // runtime failover (docs/play-multi-endpoint-design.md).
  const runUrl = root.dataset.endpoint
  if (!runUrl) throw new Error('#dawn-playground has no data-endpoint')
  const primary = playEndpoints(runUrl, location.href)
  const candidates = parseEndpointList(root.dataset.endpoints, location.href)
  const pageVersion = root.dataset.version ?? ''
  const route = new PlayRoute({ primary, candidates, expectedVersion: pageVersion })

  const ide = el('div', 'dp-ide')

  // ---- explorer sidebar: the samples as files ----
  const side = el('aside', 'dp-side')
  side.appendChild(el('div', 'dp-sidetitle', 'Samples'))
  const fileBtns: HTMLButtonElement[] = []
  SAMPLES.forEach((s, i) => {
    const b = el('button', 'dp-file', s.file)
    b.type = 'button'
    b.title = s.label
    b.addEventListener('click', () => openSample(i))
    fileBtns.push(b)
    side.appendChild(b)
  })

  // ---- editor column ----
  const main = el('div', 'dp-main')

  const bar = el('div', 'dp-bar')
  const fname = el('span', 'dp-fname')
  const checking = el('span', 'dp-checking', 'Checking…')
  checking.hidden = true
  const stale = el('span', 'dp-stale', 'This sample has changed since your edits. ')
  const staleBtn = el('button', 'dp-stale-btn', 'Use the current sample')
  staleBtn.type = 'button'
  stale.append(staleBtn)
  stale.hidden = true
  const spacer = el('div', 'dp-spacer')
  const version = el('span', 'dp-version')
  version.title = versionBadgeTitle(route.current.host, '', pageVersion)
  const viewBtn = el('button', 'dp-share dp-viewtoggle', 'Generated Code')
  viewBtn.type = 'button'
  viewBtn.title = 'Show the C and JVM code this program compiles to (and Tile IR for a tileir program); click a call to follow it'
  viewBtn.setAttribute('aria-controls', 'dp-view')
  viewBtn.setAttribute('aria-expanded', 'false')
  const shareBtn = el('button', 'dp-share', 'Share')
  shareBtn.type = 'button'
  const runBtn = el('button', 'dp-run')
  runBtn.type = 'button'
  runBtn.append('Run ', el('kbd', undefined, isMac ? '⌘⏎' : 'Ctrl ⏎'))
  runBtn.title = isMac ? 'Run (⌘ Enter)' : 'Run (Ctrl Enter)'
  bar.append(fname, checking, stale, spacer, version, viewBtn, shareBtn, runBtn)

  // The editor and, when asked for, the generated code beside it (stacked
  // under it on a narrow screen): one row, so the console stays below both.
  const work = el('div', 'dp-work')
  const editorHost = el('div', 'dp-editor')

  const outPanel = el('div', 'dp-outpanel')
  outPanel.id = 'dp-output'
  outPanel.hidden = true
  const outHead = el('div', 'dp-outhead')
  const outTitle = el('span', 'dp-outtitle', 'Output')
  const outMeta = el('span', 'dp-outmeta')
  const outClose = el('button', 'dp-outclose', '×')
  outClose.type = 'button'
  outClose.title = 'Close output'
  const helpBtn = el('button', 'dp-help')
  helpBtn.type = 'button'
  helpBtn.setAttribute('aria-label', 'Run limits')
  helpBtn.setAttribute('aria-expanded', 'false')
  helpBtn.setAttribute('aria-controls', 'dp-limits')
  // A circled question mark drawn inline: no icon font, no extra request.
  helpBtn.innerHTML =
    '<svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true" focusable="false">' +
    '<circle cx="8" cy="8" r="6.8" fill="none" stroke="currentColor" stroke-width="1.3"/>' +
    '<path d="M6.1 6.2a1.95 1.95 0 1 1 2.9 1.7c-.7.4-1 .8-1 1.5" fill="none" ' +
    'stroke="currentColor" stroke-width="1.3" stroke-linecap="round"/>' +
    '<circle cx="8" cy="11.7" r="0.85" fill="currentColor"/></svg>'
  const limits = el('div', 'dp-limits', LIMITS)
  limits.id = 'dp-limits'
  limits.setAttribute('role', 'note')
  limits.hidden = true
  // Click alone must work (touch has no hover): toggle, and close on Esc or a
  // click anywhere else.
  const setHelp = (open: boolean) => {
    limits.hidden = !open
    helpBtn.setAttribute('aria-expanded', open ? 'true' : 'false')
  }
  helpBtn.addEventListener('click', () => setHelp(limits.hidden))
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !limits.hidden) { setHelp(false); helpBtn.focus() }
  })
  document.addEventListener('click', (e) => {
    const t = e.target as Node
    if (!limits.hidden && !limits.contains(t) && !helpBtn.contains(t)) setHelp(false)
  })
  outHead.append(outTitle, outMeta, helpBtn, outClose)
  const output = el('pre', 'dp-console')
  outPanel.append(outHead, output, limits)

  // The tab last shown, which the toolbar button reopens.
  let lastTarget: Target = 'c'
  const pane = new ComparePane({
    endpoint: async () => {
      await route.ready
      return route.endpoints.compile
    },
    onConnectionFailure: async () => (await route.fail('compile')) !== null,
    code: () => view.state.doc.toString(),
    opened: (t) => {
      if (t) lastTarget = t
      viewBtn.setAttribute('aria-expanded', t ? 'true' : 'false')
      viewBtn.classList.toggle('active', t !== null)
      // `?view=` is the open tab; the hash (the program) is not touched.
      try {
        window.history.replaceState(window.history.state, '', withView(location.href, t))
      } catch {
        // a sandboxed frame may refuse; the pane works without the URL
      }
    },
    calls: (cs) => view.dispatch({ effects: setCalls.of(rangesOf(view.state.doc, cs)) }),
    picked: (id) => view.dispatch({ effects: pickCall.of(id) }),
  })
  side.id = 'dp-samples'

  // ---- the borders between the panes (panes.ts) ----
  // The breakpoint is playground.css's: under it the sample list is a strip
  // over the editor (no border to drag) and the generated code sits under
  // the editor (its border moves up and down).
  const narrowQuery = window.matchMedia('(max-width: 44rem)')
  const rem = (n: number) => n * (parseFloat(getComputedStyle(document.documentElement).fontSize) || 16)
  const shown = (p: HTMLElement) => !p.hidden
  const env = {
    mode: (): Mode => (narrowQuery.matches ? 'narrow' : 'wide'),
    store: defaultStore,
    // CodeMirror watches its own size too; asking makes the relayout land in
    // the same frame as the drag instead of the observer's next one
    // (the editor does not exist yet while the borders are built)
    resized: () => measureEditor(),
  }
  let measureEditor = () => {}
  const splits = [
    new Splitter({
      name: 'side',
      label: 'Resize the sample list',
      pane: side,
      container: ide,
      after: false,
      axis: (m) => (m === 'wide' ? 'x' : null),
      min: () => rem(8),
      restMin: () => rem(24),
      apply: applyBasis,
    }, env),
    new Splitter({
      name: 'view',
      label: 'Resize the generated code',
      pane: pane.root,
      container: work,
      after: true,
      axis: (m) => (shown(pane.root) ? (m === 'wide' ? 'x' : 'y') : null),
      min: (a: Axis) => rem(a === 'x' ? 14 : 6),
      restMin: (a: Axis) => rem(a === 'x' ? 16 : 7),
      apply: applyBasis,
    }, env),
    new Splitter({
      name: 'out',
      label: 'Resize the output',
      pane: outPanel,
      container: main,
      after: true,
      axis: () => (shown(outPanel) ? 'y' : null),
      min: () => rem(4.5),
      restMin: () => bar.offsetHeight + rem(7),
      apply: applyBasis,
    }, env),
  ]
  const [sideSplit, viewSplit, outSplit] = splits
  const relayout = () => splits.forEach((s) => s.layout())
  narrowQuery.addEventListener('change', relayout)
  // the window, or the band above the IDE, changed size: re-clamp
  new ResizeObserver(relayout).observe(ide)
  // a pane shown or hidden takes its border with it
  const watchHidden = new MutationObserver(relayout)
  watchHidden.observe(pane.root, { attributes: true, attributeFilter: ['hidden'] })
  watchHidden.observe(outPanel, { attributes: true, attributeFilter: ['hidden'] })

  work.append(editorHost, viewSplit.el, pane.root)

  main.append(bar, work, outSplit.el, outPanel)
  ide.append(side, sideSplit.el, main)
  root.appendChild(ide)
  relayout()

  // ---- current "file" state ----
  // A shared link opens as its own scratch file; otherwise the draft this
  // browser left behind; otherwise the first sample. `scratch` is what an
  // unnamed file (current = -1) counts as clean against.
  const fromHash = location.hash.length > 1 ? decodeShare(location.hash.slice(1)) : null
  // `?sample=<name>` opens that sidebar sample; a hash is a program and wins
  // over it, and it wins over the draft, since the link names what to show.
  const named =
    fromHash == null
      ? sampleOfSearch(
          location.search,
          SAMPLES.map((s) => s.file),
        )
      : null
  let draft = fromHash == null && named == null ? loadDraft() : null
  // Digest of the sample text the buffer started from, saved with the draft. A
  // draft whose sample has since changed is dropped when it was never edited;
  // otherwise it is kept, marked stale until the user reverts to the sample.
  let draftSrc = ''
  let dropped = -1 // the sample whose untouched draft was dropped: reopen it, current
  if (draft) {
    const inRange = draft.file >= 0 && draft.file < SAMPLES.length
    const r = resolveDraft(draft, inRange ? SAMPLES[draft.file].code : null)
    if (r.kind === 'sample') {
      dropped = r.file
      draft = null
    } else if (r.kind === 'open') draft = null
    else draftSrc = r.src
  }
  let current = 0
  let scratch = ''
  let initialCode = SAMPLES[0].code
  if (fromHash != null) {
    current = -1
    scratch = fromHash
    initialCode = fromHash
  } else if (named != null) {
    current = named
    initialCode = SAMPLES[named].code
  } else if (dropped >= 0) {
    current = dropped
    initialCode = SAMPLES[dropped].code
  } else if (draft) {
    current = draft.file >= 0 && draft.file < SAMPLES.length ? draft.file : -1
    scratch = draft.base
    initialCode = draft.code
  }
  if (fromHash == null && current >= 0 && !draft) draftSrc = digest(SAMPLES[current].code)
  const baseline = () => (current >= 0 ? SAMPLES[current].code : scratch)
  const lsp = new DawnLspClient(route.endpoints.lsp)

  function refreshChrome() {
    const name = current >= 0 ? SAMPLES[current].file : 'shared.dawn'
    const dirty = view && view.state.doc.toString() !== baseline()
    fname.textContent = dirty ? `${name} •` : name
    fileBtns.forEach((b, i) => b.classList.toggle('active', i === current))
    stale.hidden = !(current >= 0 && draftSrc !== digest(SAMPLES[current].code))
  }

  function isDirty() {
    return view.state.doc.toString() !== baseline()
  }

  // Opening a sample replaces the buffer, so unsaved edits get a chance to
  // stay. Clicking the open sample again is a revert, and asks the same way.
  function openSample(i: number, confirmed = false) {
    if (!confirmed && isDirty()) {
      const name = current >= 0 ? SAMPLES[current].file : 'shared.dawn'
      const ask = i === current
        ? `Revert ${name} to the original sample? Your edits will be lost.`
        : `Open ${SAMPLES[i].file}? Your edits to ${name} will be lost.`
      if (!confirm(ask)) return
    }
    current = i
    draftSrc = digest(SAMPLES[i].code)
    view.dispatch({ changes: { from: 0, to: view.state.doc.length, insert: SAMPLES[i].code } })
    outPanel.hidden = true
    outPanel.dataset.phase = ''
    refreshChrome()
  }
  staleBtn.addEventListener('click', () => {
    if (current >= 0 && confirm(`Replace your edits to ${SAMPLES[current].file} with the current sample?`)) {
      openSample(current, true)
    }
  })

  // ---- editor ----
  const view = new EditorView({
    state: EditorState.create({
      doc: initialCode,
      extensions: [
        history(),
        lineNumbers(),
        highlightActiveLineGutter(),
        highlightActiveLine(),
        dawn(documentedCompletionSource(lspCompletionSource(lsp, staticCompletions, dawnCompletions))),
        dawnDiagnostics(
          () => route.endpoints.check,
          lsp,
          (busy) => (checking.hidden = !busy),
          () => { void route.fail('check') },
        ),
        lsp.extension(),
        lspHover(lsp),
        lspInlayHints(lsp),
        lspSemanticTokens(lsp),
        lspDefinition(lsp),
        lspSignatureHelp(lsp),
        lspReferences(lsp),
        lspRename(lsp),
        errorLens,
        callMarks({
          pick: (id) => pane.pick(id),
          none: () => pane.announce('No call at the cursor.'),
          release: () => (pane.hasPick() ? (pane.pick(null), true) : false),
        }),
        lintGutter(),
        bracketMatching(),
        closeBrackets(),
        indentOnInput(),
        keymap.of([
          { key: 'Mod-Enter', run: () => (run(), true) },
          { key: 'F12', run: () => goToLspDefinition(lsp, view) },
          // Monaco-style: Tab accepts the open completion, else indents.
          { key: 'Tab', run: acceptCompletion },
          ...completionKeymap,
          ...defaultKeymap,
          ...historyKeymap,
          indentWithTab,
        ]),
        EditorView.lineWrapping,
        EditorView.updateListener.of((u) => {
          if (u.docChanged) {
            lsp.update(u.state.doc.toString())
            pane.edited()
            refreshChrome()
            scheduleDraft()
          }
        }),
      ],
    }),
    parent: editorHost,
  })
  measureEditor = () => view.requestMeasure()
  wireRouteToLsp(route, lsp, initialCode, (host, nodeVersion) => {
    if (nodeVersion) version.textContent = `Dawn ${nodeVersion}`
    version.title = versionBadgeTitle(host, nodeVersion, pageVersion)
  })
  prefetchWhenOffline(lsp, loadBuiltins)
  refreshChrome()
  // A link that names a tab opens it, and opening compiles.
  const asked = targetOfSearch(location.search)
  if (asked) pane.open(asked)

  // ---- draft: debounced, so typing does not write storage per keystroke ----
  let draftTimer: ReturnType<typeof setTimeout> | null = null
  function scheduleDraft() {
    if (draftTimer != null) clearTimeout(draftTimer)
    draftTimer = setTimeout(() => {
      draftTimer = null
      saveDraft({ file: current, code: view.state.doc.toString(), base: current >= 0 ? '' : scratch, src: current >= 0 ? draftSrc : '' })
    }, 500)
  }
  // A pending write must not be lost to closing the tab inside the debounce.
  addEventListener('pagehide', () => {
    if (draftTimer == null) return
    clearTimeout(draftTimer)
    draftTimer = null
    saveDraft({ file: current, code: view.state.doc.toString(), base: current >= 0 ? '' : scratch, src: current >= 0 ? draftSrc : '' })
  })

  const currentCode = () => view.state.doc.toString()

  // ---- run ----
  let running = false
  async function run() {
    if (running) return
    running = true
    runBtn.disabled = true
    outPanel.hidden = false
    outPanel.dataset.phase = 'pending'
    outMeta.textContent = ''
    output.textContent = 'Running…'
    location.replace('#' + encodeShare(currentCode()))
    try {
      const res = await runWithFailover(route, currentCode())
      if (res.status === 429) {
        // /run and /compile share two permits: stop recompiling by itself
        pane.serviceBusy()
        render({ ok: false, phase: 'error', output: 'Server busy — try again shortly' })
      } else if (res.status === 413) {
        render({ ok: false, phase: 'error', output: 'Source too long' })
      } else {
        render((await res.json()) as RunResponse)
      }
    } catch {
      render({ ok: false, phase: 'error', output: 'Could not reach the run service' })
    } finally {
      running = false
      runBtn.disabled = false
    }
  }

  function render(r: RunResponse) {
    outPanel.dataset.phase = r.phase
    output.textContent = r.output || '(no output)'
    if (r.phase === 'run') {
      const parts = [`exit ${r.exit ?? 0}`]
      if (r.ms != null) parts.push(`${r.ms} ms`)
      if (r.truncated) parts.push('output truncated')
      outMeta.textContent = parts.join(' · ')
    } else if (r.phase === 'compile') {
      outMeta.textContent = 'compile error'
    } else if (r.phase === 'timeout') {
      outMeta.textContent = 'timed out'
    } else {
      outMeta.textContent = 'error'
    }
  }

  runBtn.addEventListener('click', run)
  viewBtn.addEventListener('click', () => (pane.isOpen() ? pane.close() : pane.open(lastTarget)))
  outClose.addEventListener('click', () => {
    outPanel.hidden = true
  })
  shareBtn.addEventListener('click', async () => {
    location.replace('#' + encodeShare(currentCode()))
    try {
      await navigator.clipboard.writeText(location.href)
      shareBtn.textContent = 'Copied!'
    } catch {
      shareBtn.textContent = 'Copy the URL'
    }
    setTimeout(() => (shareBtn.textContent = 'Share'), 1500)
  })
}

const root = document.getElementById('dawn-playground')
if (root) mount(root)
