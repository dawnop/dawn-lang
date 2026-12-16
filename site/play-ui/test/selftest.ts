import { docRenderTests } from './doc-render-tests'
// Exercise editor decisions without a browser or gateway, so regressions in
// syntax and LSP routing can run offline against the same CodeMirror objects.
import { comparePaneTests } from './compare-pane-selftest'
import {
  builtinsLoaded,
  dawn,
  dawnCompletions,
  dawnHighlight,
  importEdit,
  lexContext,
  loadBuiltins,
  staticCompletionLabels,
  staticCompletions,
} from '../src/dawn-lang'
import { BUILTINS } from '../src/builtins.generated'
import { sanitizeTests } from './sanitize-tests'
import { parseDawnDiagnostics } from '../src/lint'
import { EditorState, Text } from '@codemirror/state'
import { ensureSyntaxTree, matchBrackets } from '@codemirror/language'
import { highlightTree } from '@lezer/highlight'
import { CompletionContext } from '@codemirror/autocomplete'
import type { EditorView, Tooltip, WidgetType } from '@codemirror/view'
import {
  DAWN_LSP_PROTOCOL,
  DAWN_LSP_URI,
  DawnLspClient,
  completionInfo,
  completionInfoText,
  completionOf,
  decodeSemanticTokens,
  hoverParts,
  hoverText,
  inlayClass,
  inlayDecorations,
  inlayHintOf,
  inlayHoverTarget,
  lspCompletionSource,
  lspDiagnostics,
  lspHoverSource,
  lspPositionToOffset,
  lspWebSocketUrl,
  mergeCompletionResults,
  prefetchWhenOffline,
  referenceRows,
  renameChanges,
  offsetToLspPosition,
  semanticClass,
  semanticDecorations,
  semanticLegendOf,
  signatureHelpOf,
  signatureParts,
  typedSignatureTrigger,
  type LspSocket,
  type LspInlayHint,
} from '../src/lsp'
import { playEndpoints } from '../src/endpoints'
import { compileViewTests } from './compile-selftest'
import { panesTests } from './panes-selftest'
import { draftTests } from './draft-selftest'
import { routeTests } from './route-selftest'
import { routeWiringTests } from './route-wiring-selftest'

let fails = 0
function expect(name: string, got: unknown, want: unknown) {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) { fails++; console.log(`FAIL  ${name}: got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
  else console.log(`  ok  ${name}`)
}

// Exercise the real stream syntax tree: completion's separate lexical scan
// cannot detect a closing call parenthesis swallowed by a string token.
function callBrackets(name: string, value: string) {
  const prefix = 'pub fn main() -> Unit !io = {\n  let name = "Dawn"\n  let func = () => {\n    println('
  const doc = prefix + value + ')\n  }\n  func()\n}'
  const state = EditorState.create({ doc, extensions: [dawn()] })
  ensureSyntaxTree(state, doc.length, 5000)
  const left = prefix.length - 1, right = prefix.length + value.length
  const forward = matchBrackets(state, left, 1)
  const backward = matchBrackets(state, right + 1, -1)
  expect(name + ' forward', [forward?.matched, forward?.end?.from], [true, right])
  expect(name + ' backward', [backward?.matched, backward?.end?.from], [true, left])
}
callBrackets('plain control', '"hello Dawn"')
callBrackets('issue 83', '"hello form $name"')
callBrackets('multiple interpolations', '"$name / $name / ${name}"')
callBrackets('nested expression', '"${if true { foo(1) } else { 2 }}"')
callBrackets('nested string braces', '"${foo("}")}"')
callBrackets('nested interpolation', '"${foo("${name}")}"')
callBrackets('triple interpolation', '"""hello $name\n${foo(1)}\nend"""')
callBrackets('raw control', '`raw $name ${)}\ntext`')
callBrackets('escaped dollar and quote', '"\\$name \\" $name"')
callBrackets('comment braces in interpolation', '"""${foo(\n# } not a delimiter\n1)}"""')
const editDoc = 'println("$name")\nprintln("tail")'
let editState = EditorState.create({ doc: editDoc, extensions: [dawn()] })
ensureSyntaxTree(editState, editDoc.length, 5000)
editState = editState.update({ changes: { from: 10, to: 14, insert: '{foo("}")}' } }).state
ensureSyntaxTree(editState, editState.doc.length, 5000)
const editedClose = editState.doc.line(1).to - 1
expect('incremental interpolation edit',
  [matchBrackets(editState, 7, 1)?.matched, matchBrackets(editState, 7, 1)?.end?.from],
  [true, editedClose])
const recoveryDoc = 'println("unfinished\nprintln("tail")'
const recovery = EditorState.create({ doc: recoveryDoc, extensions: [dawn()] })
ensureSyntaxTree(recovery, recoveryDoc.length, 5000)
expect('ordinary string recovers at newline',
  matchBrackets(recovery, recoveryDoc.lastIndexOf('('), 1)?.matched, true)
const blankRecoveryDoc = 'println("unfinished\n\nprintln("tail")'
const blankRecovery = EditorState.create({ doc: blankRecoveryDoc, extensions: [dawn()] })
ensureSyntaxTree(blankRecovery, blankRecoveryDoc.length, 5000)
expect('ordinary string recovers over blank line',
  matchBrackets(blankRecovery, blankRecoveryDoc.lastIndexOf('('), 1)?.matched, true)
// The classes the editor paints, read off the real syntax tree. The name
// after `fn` must reach tok-def: a token named `def` was resolved by
// StreamLanguage's legacy table instead of tokenTable (issue #350).
function stateTokenClasses(state: EditorState) {
  const doc = state.doc.toString()
  const out: [string, string][] = []
  highlightTree(ensureSyntaxTree(state, doc.length, 5000)!, dawnHighlight, (from, to, cls) => {
    out.push([doc.slice(from, to), cls])
  })
  return out
}
function tokenClasses(doc: string) {
  return stateTokenClasses(EditorState.create({ doc, extensions: [dawn()] }))
}
expect('definition name gets tok-def', tokenClasses('fn area(s: Shape) -> Float = 1.0'), [
  ['fn', 'tok-keyword'], ['area', 'tok-def'], ['s', 'tok-variableName'],
  ['Shape', 'tok-typeName'], ['Float', 'tok-typeName'], ['1.0', 'tok-number'],
])
expect('only the name after fn is a definition', tokenClasses('pub fn go() -> Unit = go()'), [
  ['pub', 'tok-keyword'], ['fn', 'tok-keyword'], ['go', 'tok-def'],
  ['Unit', 'tok-typeName'], ['go', 'tok-variableName'],
])
// Keep the two flash_attn imports verbatim, including the blank line.
const importDoc = 'use std/math.{exp as host_exp}\n\nuse std/narrow.{BF16, F32, f32}\nlet as = f32(host_exp(1.0))'
expect('flash_attn imports preserve all names and the following code', tokenClasses(importDoc), [
  ['use', 'tok-keyword'], ['std', 'tok-variableName'], ['math', 'tok-variableName'],
  ['exp', 'tok-variableName'], ['as', 'tok-keyword'], ['host_exp', 'tok-variableName'],
  ['use', 'tok-keyword'], ['std', 'tok-variableName'], ['narrow', 'tok-variableName'],
  ['BF16', 'tok-typeName'], ['F32', 'tok-typeName'], ['f32', 'tok-variableName'],
  ['let', 'tok-keyword'], ['as', 'tok-variableName'], ['f32', 'tok-variableName'],
  ['host_exp', 'tok-variableName'], ['1.0', 'tok-number'],
])
// Each character names the class of a standalone `as`: keyword or variable.
// Newlines follow module_use's skip_nl sites, rather than a whole-list flag.
const importCases: [string, string][] = [
  ['use a/b as ab', 'k'],
  ['use a/java as local', 'k'],
  ['use java as local', 'v'],
  ['use _ as local', 'v'],
  ['use A as local', 'v'],
  ['use a.{true as local}', 'v'],
  ['use a.{test as local}', 'k'],
  ['use a/b.{X as Y}', 'k'],
  ['use a/b.{f as g, X as Y}', 'kk'],
  ['use a/b.{\n\n  X as Y,\n  f as g, # tail\n\n}\nlet as = 1', 'kkv'],
  ['use as/b.{as as local, f as as}', 'vvkkv'],
  ['use a/b as as', 'kv'],
  ['use a/b.{as}', 'v'],
  ['use as/as/as as as', 'vvvkv'],
  ['use a/b.{f as as, as as local,}', 'kvvk'],
  ['use a/b.{f\n, as as local\n, X as Y\n}', 'vkk'],
  ['use a/b.{f # tail\n, g as h, # tail\n}', 'k'],
  ['use a/b\nas', 'v'],
  ['use\nas as', 'vv'],
  ['use a/\nas as', 'vv'],
  ['use a.\n{as as local}', 'vv'],
  ['use a.{f\nas local}', 'v'],
  ['use a.{f as\nas as}', 'kvv'],
  ['use a as\nas as', 'kvv'],
  ['use a.{f as g as h}', 'kv'],
  ['use a as b as c', 'kv'],
  ['use a.{f + as}', 'v'],
  ['use a.{f 1 as}', 'v'],
  ['use a.{f "use a/b" as}', 'v'],
  ['use a.{f} as', 'v'],
  ['let as = 1', 'v'],
  ['use a/b ask ab\nuse a/b.{f ask g}\nask', ''],
  ['use java "java.lang.Math"\nas', 'v'],
  ['# use a/b.{X as Y}\nas', 'v'],
  ['let text = "use a/b.{X as Y}"\nas', 'v'],
  ['"""use a/b.{\nX as Y}\n"""\nas', 'v'],
  ['`use a/b.{\nX as Y}`\nas', 'v'],
  ['"${use a/b as alias}"\nas', 'vv'],
]
for (const [doc, want] of importCases) {
  expect('contextual import as: ' + JSON.stringify(doc),
    tokenClasses(doc).filter(([text]) => text === 'as').map(([, cls]) => cls === 'tok-keyword' ? 'k' : cls === 'tok-variableName' ? 'v' : cls).join(''), want)
}
expect('ask is a complete identifier', tokenClasses('use a/b ask ab'), [
  ['use', 'tok-keyword'], ['a', 'tok-variableName'], ['b', 'tok-variableName'],
  ['ask', 'tok-variableName'], ['ab', 'tok-variableName'],
])
// Reuse a parsed prefix across edits and independent branches. The long list
// crosses StreamLanguage's cached state chunks, exercising copyState as well
// as its newline callback (including blank lines).
const importPrefix = 'use a/b.{\n' + '  f, # cached entry\n'.repeat(80)
const importBase = EditorState.create({ doc: importPrefix + '  as as local, X as Y}\nlet as = 1', extensions: [dawn()] })
stateTokenClasses(importBase)
let importState = importBase
const compareImportEdit = (name: string, from: number, to: number, insert: string) => {
  importState = importState.update({ changes: { from, to, insert } }).state
  expect(name, stateTokenClasses(importState), tokenClasses(importState.doc.toString()))
}
importState = EditorState.create({ doc: 'use a/b.{f as g, X as Y}\nlet as = 1', extensions: [dawn()] })
stateTokenClasses(importState)
compareImportEdit('incremental single-line import becomes multiline', 9, 9, '\n')
const commaAt = importState.doc.toString().indexOf(',')
compareImportEdit('incremental second entry moves to a new line', commaAt + 1, commaAt + 1, '\n')
importState = importBase
compareImportEdit('incremental import gains a blank line', importPrefix.length, importPrefix.length, '\n')
let aliasAt = importState.doc.toString().indexOf('as local')
compareImportEdit('incremental as becomes ask', aliasAt + 2, aliasAt + 2, 'k')
compareImportEdit('incremental ask becomes as', aliasAt + 2, aliasAt + 3, '')
compareImportEdit('incremental rename deleted', aliasAt, aliasAt + 3, '')
compareImportEdit('incremental rename inserted', aliasAt, aliasAt, 'as ')
const closeAt = importState.doc.toString().indexOf('}')
compareImportEdit('incremental list closes before plain as', closeAt, closeAt, '}\nlet as = 2\n')
expect('cached original survives edited branches', stateTokenClasses(importBase), tokenClasses(importBase.doc.toString()))
importState = importBase
compareImportEdit('independent branch removes use', 0, 3, 'let')
callBrackets('nested character and raw braces', '"${foo(\'}\', `}`)}"')
callBrackets('blank line in triple string', '"""$name\n\nend"""')
// A char literal is one code point or one escape (`\u{...}` through its `}`),
// and only `${` opens an interpolation (#708).
callBrackets('unicode escape char', "'\\u{0000}'")
callBrackets('non-BMP char', "'\u{1F600}'")
callBrackets('escaped quote char', "'\\''")
callBrackets('trailing dollar', '"impl$"')
callBrackets('lone dollar', '"$"')
callBrackets('dollar digit', '"$5"')
callBrackets('dollar in escaped quotes', '"\\"$1\\""')
expect('lone dollar is plain string text', tokenClasses('"$"'), [['"$"', 'tok-string']])
expect('dollar brace is an interpolation', tokenClasses('"${x}"'), [
  ['"', 'tok-string'], ['${', 'tok-interp'], ['x', 'tok-variableName'], ['}', 'tok-interp'], ['"', 'tok-string'],
])

// ---- diagnostics parser, fed real compiler output (strip_dir applied) ----
const report = `error: main must be pub
  --> prog.dawn:1:4
  |
1 | fn main() -> Unit !io = {
  |    ^^^^
  = hint: write pub fn main() -> Unit !io
error: annotated type is Int but the initializer is String
  --> prog.dawn:2:16
  |
2 |   let x: Int = "oops"
  |                ^^^^^^
error: undefined variable: y
  --> prog.dawn:3:11
  |
3 |   println(y)
  |           ^
3 errors`
const docText = Text.of(`fn main() -> Unit !io = {
  let x: Int = "oops"
  println(y)
}`.split('\n'))
const diags = parseDawnDiagnostics(report, docText)
expect('three diagnostics', diags.length, 3)
expect('d1 span = main', [diags[0].from, diags[0].to], [3, 7])
expect('d1 hint folded in', diags[0].message.includes('hint: write pub'), true)
expect('d2 span = "oops"', [diags[1].from, diags[1].to], [docText.line(2).from + 15, docText.line(2).from + 21])
expect('d3 severity', diags[2].severity, 'error')

// ---- the builtin table is a lazy chunk (docs/play-lsp-client-design.md) ----
// These run first, while nothing has loaded the table yet. A live LSP answers
// without it; a client that is not ready, or a request that fails, gets it.
{
  const doc = 'pub fn main() -> Unit !io = pri'
  const state = EditorState.create({ doc })
  const ctx = () => new CompletionContext(state, doc.length, false)
  const live = lspCompletionSource({
    isReady: () => true,
    completionList: async () => ({ items: [{ label: 'println', kind: 3 }], isIncomplete: false }),
  } as unknown as DawnLspClient, staticCompletions, dawnCompletions)
  const liveResult = await live(ctx())
  expect('a live LSP answer does not fetch the builtin table', [
    builtinsLoaded() === null, liveResult?.options.some((o) => o.label === 'println'),
    liveResult?.options.some((o) => o.label === 'str.trim'),
  ], [true, true, false])
  let statusListener: ((s: string) => void) | null = null
  let prefetches = 0
  prefetchWhenOffline({
    onStatus: (l: (s: string) => void) => { statusListener = l; l('connecting'); return () => {} },
  } as unknown as DawnLspClient, () => prefetches++)
  expect('no prefetch while the LSP is connecting', prefetches, 0)
  statusListener!('ready')
  expect('no prefetch while the LSP is ready', prefetches, 0)
  statusListener!('fallback')
  expect('a dropped LSP prefetches the table', prefetches, 1)
  const down = lspCompletionSource({
    isReady: () => false,
    completionList: async () => { throw new Error('must not be asked') },
  } as unknown as DawnLspClient, staticCompletions, dawnCompletions)
  const downResult = await down(ctx())
  expect('LSP down: builtins still complete, prelude bare and modules qualified', [
    downResult?.options.some((o) => o.label === 'println'),
    downResult?.options.some((o) => o.label === 'str.trim'),
    builtinsLoaded() !== null,
  ], [true, true, true])
  const failing = lspCompletionSource({
    isReady: () => true,
    completionList: async () => { throw new Error('timed out') },
  } as unknown as DawnLspClient, staticCompletions, dawnCompletions)
  const failedResult = await failing(ctx())
  expect('LSP request failure: builtins complete', failedResult?.options.some((o) => o.label === 'println'), true)
}
const builtinTable = (await loadBuiltins())!

// ---- completion context awareness ----
function completeAt(doc: string, marker = '‸') {
  const pos = doc.indexOf(marker)
  const text = doc.replace(marker, '')
  const state = EditorState.create({ doc: text, extensions: [dawn()] })
  ensureSyntaxTree(state, text.length, 5000)
  return dawnCompletions(new CompletionContext(state, pos, false))
}
expect('inside string: none', completeAt('fn f() -> Unit = println("pri‸")'), null)
expect('unterminated string: none', completeAt('fn f() -> Unit = println("pri‸'), null)
expect('triple string: none', completeAt('fn f() -> String = \"\"\"\n  multi li‸'), null)
expect('raw string: none', completeAt('fn f() -> String = `raw te‸'), null)
expect('after closed string: completes', completeAt('pub fn main() -> Unit !io = { println("x") ++ pri‸ }') !== null, true)
expect('inside comment: none', completeAt('# comment pri‸'), null)
expect('after fn: none', completeAt('fn ma‸'), null)
expect('after let: none', completeAt('fn f() -> Unit = { let co‸'), null)
expect('use line: none', completeAt('use pl‸'), null)
expect('after dot: none', completeAt('fn f() -> Unit = x.le‸'), null)
const eff = completeAt('fn f() -> Unit !i‸')
expect('effect row offers io only', eff!.options.map((o) => o.label), ['io'])
const effBare = completeAt('fn g() -> Unit !‸')
expect('bare ! pops io', effBare!.options.map((o) => o.label), ['io'])
const declaredEffect = completeAt('effect Ask { fn ask() -> Int }\nfn f() -> Int !A‸')
expect('effect row offers local effect', declaredEffect!.options.some(o => o.label === 'Ask'), true)
const associatedEffect = completeAt('trait P[T] { effect E\n fn run(x: T) -> Int !T.E }\nfn f() -> Int !‸')
expect('effect row does not offer an unqualified associated member', associatedEffect!.options.some(o => o.label === 'E'), false)
const expr = completeAt('pub fn main() -> Unit !io = pri‸')
expect('expression: has println', expr!.options.some((o) => o.label === 'println'), true)
const local = completeAt('fn my_helper(n: Int) -> Int = n\npub fn main() -> Unit !io = my‸')
expect('own fn completes', local!.options.some((o) => o.label === 'my_helper' && o.type === 'function'), true)
const ctor = completeAt('type Shape =\n  | Circle(r: Float)\n  | Square(s: Float)\npub fn main() -> Unit !io = { let x = Ci‸ }')
expect('ADT ctor completes', ctor!.options.some((o) => o.label === 'Circle'), true)
expect('uppercase filters lowercase', ctor!.options.every((o) => /^[A-Z]/.test(o.label)), true)
expect('dollar name is string text: none',
  completeAt('pub fn main() -> Unit !io = { let name = "x"\n  println("hi $na‸") }'), null)
// lexContext follows the interpolation stack (#709)
const ctxAt = (doc: string, marker = '‸') => lexContext(doc.replace(marker, ''), doc.indexOf(marker))
expect('string inside interpolation keeps the outer string open',
  [ctxAt('"${f("a")} ta‸il"'), ctxAt('"${f("a")} tail"‸')], ['string', 'code'])
expect('inside a nested string in an interpolation', ctxAt('"${f("a‸")}"'), 'string')
expect('code brace inside interpolation does not end it',
  [ctxAt('"${ Box { v: 1 }, ‸'), ctxAt('"${ Box { v: 1 } }‸ tail"')], ['interp', 'string'])
expect('escaped dollar is text', ctxAt('"\\$args‸"'), 'string')
expect('cursor between dollar and brace is still string', ctxAt('"$‸{x}"'), 'string')
expect('after dollar brace is interpolation code', ctxAt('"${‸x}"'), 'interp')
const interpBrace = completeAt('pub fn main() -> Unit !io = println("v=${to_st‸")')
expect('brace interp completes', interpBrace!.options.some((o) => o.label === 'to_string'), true)
const ty = completeAt('fn f(s: Str‸')
expect('builtin type String completes', ty!.options.some((o) => o.label === 'String' && o.type === 'type'), true)
const un = completeAt('pub fn main() -> Uni‸')
expect('builtin type Unit completes', un!.options.some((o) => o.label === 'Unit'), true)
const self = completeAt('fn solo() -> Int = so‸')
expect('recursive self-reference completes', self!.options.some((o) => o.label === 'solo'), true)

// ---- static completion never offers a module function bare (#320) ----
// A bare `trim` does not compile; only `str.trim` after `use std/str` does.
// The check runs over the generated table, so a regenerated table that loses
// the prelude/module split fails here, not in a reader's editor.
const moduleOnly = new Set(BUILTINS.filter((b) => b.module).map((b) => b.name))
for (const b of BUILTINS) if (!b.module) moduleOnly.delete(b.name)
const anywhere = completeAt('pub fn main() -> Unit !io = tri‸')!
const bareModuleLabels = anywhere.options.map((o) => o.label).filter((l) => moduleOnly.has(l))
expect('no static label is a bare module function', bareModuleLabels, [])
expect('module functions complete qualified', anywhere.options.some((o) => o.label === 'str.trim'), true)
expect('prelude completes bare', anywhere.options.some((o) => o.label === 'println'), true)
const labels = staticCompletionLabels(builtinTable)
expect('every module label is qualified', labels.module.every((l) => /^[a-z_]\w*\.\w+$/.test(l)), true)
expect('prelude and module halves are both present', [labels.prelude.length > 0, labels.module.length > 0], [true, true])
const member = completeAt('use std/str\npub fn main() -> Unit !io = println(str.tr‸)')!
expect('after a module alias: its members, bare after the dot',
  [member.options.some((o) => o.label === 'trim'), member.options.every((o) => !o.label.includes('.'))], [true, true])
expect('after a module alias: replaces only the member', member.from, 'use std/str\npub fn main() -> Unit !io = println(str.'.length)
expect('after an unknown qualifier: none', completeAt('fn f() -> Unit = x.str.tr‸'), null)
// Picking `str.trim` inserts it and the `use`, so the result compiles.
function pick(doc: string, label: string) {
  const pos = doc.indexOf('‸')
  let state = EditorState.create({ doc: doc.replace('‸', ''), extensions: [dawn()] })
  const result = dawnCompletions(new CompletionContext(state, pos, true))!
  const option = result.options.find((o) => o.label === label)!
  const fakeView = { state, dispatch: (spec: Parameters<EditorState['update']>[0]) => { state = state.update(spec).state } }
  ;(option.apply as (v: unknown, c: unknown, f: number, t: number) => void)(fakeView, option, result.from, pos)
  return [state.doc.toString(), state.selection.main.head]
}
const picked = pick('pub fn main() -> Unit !io = println(tri‸)', 'str.trim')
expect('picking a module function adds its use', picked,
  ['use std/str\n\npub fn main() -> Unit !io = println(str.trim)', 'use std/str\n\npub fn main() -> Unit !io = println(str.trim'.length])
const pickedMember = pick('use std/str\npub fn main() -> Unit !io = println(str.tr‸)', 'trim')
expect('picking a member keeps an existing use', pickedMember,
  ['use std/str\npub fn main() -> Unit !io = println(str.trim)', 'use std/str\npub fn main() -> Unit !io = println(str.trim'.length])
expect('import goes on top without uses', importEdit('pub fn main() -> Unit !io = {}', 'std/str'), { from: 0, insert: 'use std/str\n\n' })
expect('import goes after the last use', importEdit('use std/list\nfn f() -> Int = 1', 'std/str'), { from: 13, insert: 'use std/str\n' })
expect('existing import is kept', importEdit('use std/str\nfn f() -> Int = 1', 'std/str'), null)
expect('a longer path is not the import', importEdit('use std/strx\n', 'std/str'), { from: 13, insert: 'use std/str\n' })

// ---- browser/LSP adapter: UTF-16 ranges and safe result shaping ----
const unicode = 'α😀z\nnext'
expect('offset -> LSP UTF-16', offsetToLspPosition(unicode, 3), { line: 0, character: 3 })
expect('offset -> LSP second line', offsetToLspPosition(unicode, 7), { line: 1, character: 2 })
expect('LSP UTF-16 -> offset', lspPositionToOffset(unicode, { line: 0, character: 3 }), 3)
const unicodeDiagnostic = lspDiagnostics([{
  range: { start: { line: 0, character: 1 }, end: { line: 0, character: 3 } },
  severity: 2,
  message: 'emoji warning',
}], unicode)[0]
expect(
  'LSP diagnostic UTF-16 span',
  [unicodeDiagnostic.from, unicodeDiagnostic.to, unicodeDiagnostic.severity],
  [1, 3, 'warning'],
)
expect('HTTPS endpoint becomes WSS', lspWebSocketUrl('/api/lsp', 'https://example.test/play'), 'wss://example.test/api/lsp')
// The page and the service on one origin (the default build) and on two
// (DAWN_SITE_PLAY_ORIGIN set): every sibling stays on the run URL's origin,
// never the page's, and the LSP scheme follows the service's.
expect('relative endpoint stays on the page origin', playEndpoints('/api/run', 'https://site.example.test/zh/playground.html'), {
  run: 'https://site.example.test/api/run',
  check: 'https://site.example.test/api/check',
  compile: 'https://site.example.test/api/compile',
  health: 'https://site.example.test/api/health',
  lsp: 'wss://site.example.test/api/lsp',
})
expect('absolute endpoint moves every service to its origin', playEndpoints('https://play.example.test/api/run', 'https://site.example.test/playground.html'), {
  run: 'https://play.example.test/api/run',
  check: 'https://play.example.test/api/check',
  compile: 'https://play.example.test/api/compile',
  health: 'https://play.example.test/api/health',
  lsp: 'wss://play.example.test/api/lsp',
})
expect('plain http service gets plain ws', playEndpoints('http://127.0.0.1:18097/api/run', 'http://127.0.0.1:8000/playground.html').lsp, 'ws://127.0.0.1:18097/api/lsp')
let badEndpoint = ''
try { playEndpoints('https://play.example.test/api/', 'https://site.example.test/') } catch (e) { badEndpoint = String(e) }
expect('an endpoint that is not a run URL is refused', badEndpoint.includes('does not end in /run'), true)
expect('markdown hover fence is plain text', hoverText('```dawn\nfn f() -> Int\n```'), 'fn f() -> Int')
// a `##` doc after the fence (docs/lsp-hover-design.md §A3): the code stays
// code, and the doc keeps its own Markdown fences after the protocol rule
const documented = {
  kind: 'markdown',
  value: '```dawn\nfn helper(n: Int) -> Int\n```\n\n---\n\n`n` past the limit.\n\nExample:\n```dawn\nhelper(1)\n```',
}
expect('a documented hover splits into code and doc', hoverParts(documented), {
  code: 'fn helper(n: Int) -> Int',
  doc: '`n` past the limit.\n\nExample:\n```dawn\nhelper(1)\n```',
})
expect('a documented hover keeps doc fences', hoverText(documented).includes('```dawn\nhelper(1)\n```'), true)
expect('a documented hover reads code, blank line, doc', hoverText(documented),
  'fn helper(n: Int) -> Int\n\n`n` past the limit.\n\nExample:\n```dawn\nhelper(1)\n```')
expect('an undocumented hover has no doc', hoverParts('```dawn\nInt\n0xFF = 255\n```'), { code: 'Int\n0xFF = 255', doc: '' })
expect('a plaintext hover keeps literal documentation', hoverParts({ kind: 'plaintext', value: 'Int' }), { code: '', doc: 'Int', kind: 'plaintext' })
// a doc link the server resolved (§A5) shows as its code span; the file:// URI
// names a path on the Playground's server and does not reach the tooltip
expect('a resolved doc link reaches the renderer intact',
  hoverParts('```dawn\nfn f() -> Int\n```\n\n---\n\nSee [`g`](file:///srv/play/main.dawn#L3,4) and [`h`].').doc,
  'See [`g`](file:///srv/play/main.dawn#L3,4) and [`h`].')
// one the server left as written (the Playground's std is compiled in and has
// no file to link to) loses its brackets the same way
expect('an unresolved doc link reaches the renderer intact',
  hoverParts('```dawn\nfn len(s: String) -> Int\n```\n\n---\n\nCounts what [`code_points`] yields; see [`str.take`].').doc,
  'Counts what [`code_points`] yields; see [`str.take`].')

// ---- inlay hints (docs/lsp-hover-design.md §A4) ----
expect('an inlay hint keeps its label, kind and the padding that is on', inlayHintOf({
  position: { line: 1, character: 8 }, label: '!Fs', kind: 1, paddingLeft: true, paddingRight: false,
  tooltip: 'Filesystem effects',
}), { position: { line: 1, character: 8 }, label: '!Fs', kind: 1, paddingLeft: true, tooltip: 'Filesystem effects' })
expect('an inlay hint without a position or a string label is dropped', [
  inlayHintOf({ label: ': Int' }),
  inlayHintOf({ position: { line: 0, character: 0 }, label: [{ value: ': Int' }] }),
  inlayHintOf({ position: { line: 0, character: 0 }, label: '' }),
], [null, null, null])
const markupHint = { position: { line: 0, character: 6 }, label: ': List[Int]',
  tooltip: { kind: 'markdown', value: '```dawn\nList[Int]\n```' } }
expect('an inlay keeps its MarkupContent tooltip', inlayHintOf(markupHint), markupHint)
expect('an invalid inlay tooltip is ignored', [
  inlayHintOf({ ...markupHint, tooltip: { kind: 'html', value: '<b>List[Int]</b>' } })?.tooltip,
  inlayHintOf({ ...markupHint, tooltip: { kind: 'markdown', value: 42 } })?.tooltip,
  inlayHintOf({ ...markupHint, tooltip: { value: 'List[Int]' } })?.tooltip,
], [undefined, undefined, undefined])
expect('an inlay widget is classed by kind and padding', [
  inlayClass({ position: { line: 0, character: 0 }, label: ': Int', kind: 1 }),
  inlayClass({ position: { line: 0, character: 0 }, label: '!Fs', kind: 1, paddingLeft: true }),
  inlayClass({ position: { line: 0, character: 0 }, label: 'gap:', kind: 2, paddingRight: true }),
], ['dp-inlay dp-inlay-type', 'dp-inlay dp-inlay-type dp-inlay-pl', 'dp-inlay dp-inlay-param dp-inlay-pr'])
{
  const text = 'let xs = f()\nlet n = 1'
  const set = inlayDecorations([
    { position: { line: 1, character: 5 }, label: ': Int', kind: 1 },
    { position: { line: 0, character: 6 }, label: ': List[Int]', kind: 1 },
    { position: { line: 0, character: 12 }, label: '!Fs', kind: 1, paddingLeft: true },
  ], text)
  const at: number[] = []
  set.between(0, text.length, (from) => { at.push(from) })
  expect('inlay hints become widgets at their offsets, in document order', at, [6, 12, 18])
}
{
  // CodeMirror's widget branch supplies (hint offset, 1). Real code can supply
  // that same pair, so the hover route must also know which DOM was hit.
  const text = 'let xs = f()'
  const offset = 6
  const view = { state: EditorState.create({ doc: text }) } as EditorView
  // Only the DOM operations used by the widgets/tooltip renderer are needed;
  // this does not simulate browser layout or CodeMirror's pointer coordinates.
  class HoverDOM {
    parentNode: HoverDOM | null = null
    children: HoverDOM[] = []
    className = ''
    private text = ''
    get textContent(): string { return this.text + this.children.map((c) => c.textContent).join('') }
    set textContent(value: string) { this.text = value; this.children = [] }
    classList = { add: (_name: string) => {} }
    rect = { left: 60, right: 140, top: 20, bottom: 36 }
    appendChild(child: HoverDOM): void { child.parentNode = this; this.children.push(child) }
    contains(node: HoverDOM | null): boolean {
      for (let at = node; at != null; at = at.parentNode) if (at === this) return true
      return false
    }
    getBoundingClientRect() { return this.rect }
  }
  const originalDocument = globalThis.document
  Object.assign(globalThis, { document: { createElement: () => new HoverDOM(), createTextNode: (text: string) => { const node = new HoverDOM(); node.textContent = text; return node } } })
  try {
    const content = new HoverDOM()
    const codeDOM = new HoverDOM()
    content.appendChild(codeDOM)
    const hint: LspInlayHint = { position: { line: 0, character: offset }, label: ': List[Int]' }
    const widgetFor = (hint: LspInlayHint) => inlayDecorations([hint], text).iter().value!.spec.widget as WidgetType
    const widget = widgetFor(hint)
    const hintDOM = widget.toDOM(view)
    content.appendChild(hintDOM as unknown as HoverDOM)
    const hit = (target: HoverDOM | HTMLElement | null) => inlayHoverTarget(content as unknown as HTMLElement, target as Node | null)
    const requests: number[] = []
    const neighbour = { contents: 'fn f() -> List[Int]', range: {
      start: { line: 0, character: 9 }, end: { line: 0, character: 10 },
    } }
    const client = {
      isReady: () => true,
      hover: async (at: number) => { requests.push(at); return neighbour },
    }
    let hovered = hit(hintDOM)
    expect('the inlay hover target is the widget under the pointer', [hovered?.hint, hovered?.dom === hintDOM], [hint, true])
    const labelChild = new HoverDOM()
    ;(hintDOM as unknown as HoverDOM).appendChild(labelChild)
    expect('a target inside the inlay still finds its hint', hit(labelChild)?.hint, hint)
    expect('real code and targets outside the editor are not inlays', [hit(codeDOM), hit(null), hit(new HoverDOM())], [null, null, null])
    const source = lspHoverSource(client, () => hovered)
    expect('a tooltip-less inlay never shows its neighbour hover', await source(view, offset, 1), null)
    expect('an inlay never requests ordinary code hover', requests, [])
    hovered = hit(codeDOM)
    const code = await source(view, offset, 1) as Tooltip
    expect('real code at the same offset and side keeps its hover range', [code.pos, code.end, requests], [9, 10, [offset]])
    expect('real code keeps its ordinary document anchor', code.create(view).getCoords, undefined)
    for (const tooltip of ['The inferred list type', { kind: 'plaintext', value: 'List of integers' }, markupHint.tooltip]) {
      const withTooltip = inlayHintOf({ ...hint, tooltip })!
      const dom = widgetFor(withTooltip).toDOM(view)
      content.appendChild(dom as unknown as HoverDOM)
      hovered = hit(dom)
      const own = await source(view, offset, 1) as Tooltip
      const rendered = own.create(view)
      expect('an inlay tooltip uses its own text', (rendered.dom as unknown as HoverDOM).children[0].textContent, hoverText(tooltip))
      expect('an inlay tooltip anchors at the hint offset', [own.pos, own.end], [offset, offset])
      expect('an inlay tooltip anchors at the widget rectangle', rendered.getCoords?.(offset), (dom as unknown as HoverDOM).rect)
      expect('a tooltip change invalidates widget reuse', widget.eq(widgetFor(withTooltip)), false)
    }
    expect('hint tooltips never request the neighbour', requests, [offset])
    const empty = widgetFor({ ...hint, tooltip: '  ' }).toDOM(view)
    content.appendChild(empty as unknown as HoverDOM)
    hovered = hit(empty)
    expect('an empty inlay tooltip shows nothing', await source(view, offset, 1), null)
    hovered = null
    let finish!: (value: typeof neighbour) => void
    const delayed = lspHoverSource({
      isReady: () => true,
      hover: () => new Promise<typeof neighbour>((resolve) => { finish = resolve }),
    }, () => hovered)
    const pending = delayed(view, offset, 1)
    hovered = hit(hintDOM)
    finish(neighbour)
    expect('a delayed code hover cannot appear after entering a hint', await pending, null)
  } finally {
    Object.assign(globalThis, { document: originalDocument })
  }
}
// ---- semantic tokens (docs/lsp-references-design.md §T2) ----
{
  const legend = { tokenTypes: ['function', 'namespace', 'enumMember', 'variable'], tokenModifiers: ['mutable', 'declaration'] }
  expect('a legend is read from a range provider, in the server\'s order',
    semanticLegendOf({ semanticTokensProvider: { legend, range: true, full: false } }),
    { types: legend.tokenTypes, modifiers: legend.tokenModifiers })
  expect('no range, no legend, or a name that is not letters: no tokens', [
    semanticLegendOf({ semanticTokensProvider: { legend, full: true } }),
    semanticLegendOf({}),
    semanticLegendOf({ semanticTokensProvider: { legend: { tokenTypes: ['a b'], tokenModifiers: [] }, range: true } }),
    semanticLegendOf({ semanticTokensProvider: { legend: { tokenTypes: [], tokenModifiers: [] }, range: true } }),
  ], [null, null, null, null])
  // The legend here is not the real server's order: decoding has to go
  // through it. A name after an astral character sits two code units on per
  // character, which JavaScript offsets already are.
  const text = 'var \u{1F600}x = Some(n)\nlet y = str.len(x)'
  const tokens = decodeSemanticTokens([
    0, 6, 1, 3, 3, // x: variable, mutable + declaration
    0, 4, 4, 2, 0, // Some: enumMember
    1, 8, 3, 1, 0, // str: namespace
    0, 4, 3, 0, 0, // len: function
    0, 4, 1, 9, 0, // type index past the legend: dropped
    0, 2, 9, 3, 0, // runs past its line: dropped
    5, 0, 1, 3, 0, // past the text: decoding stops
  ], { types: legend.tokenTypes, modifiers: legend.tokenModifiers }, text)
  expect('semantic tokens decode through the legend, over UTF-16 offsets', tokens.map((t) => [
    text.slice(t.from, t.to), t.type, t.modifiers,
  ]), [
    ['x', 'variable', ['mutable', 'declaration']],
    ['Some', 'enumMember', []],
    ['str', 'namespace', []],
    ['len', 'function', []],
  ])
  expect('a token is classed by its type and each modifier', semanticClass(tokens[0]),
    'dp-sem dp-sem-variable dp-sem-mutable dp-sem-declaration')
  const at: number[][] = []
  semanticDecorations(tokens).between(0, text.length, (from, to) => { at.push([from, to]) })
  expect('semantic tokens become marks over their spans', at, [[6, 7], [10, 14], [26, 29], [30, 33]])
}
const merged = mergeCompletionResults(
  [{ label: 'same', detail: 'server' }, { label: 'semantic' }],
  { from: 4, options: [{ label: 'same', detail: 'static' }, { label: 'builtin' }] },
)
expect('completion is server-first and deduplicated', merged.options.map((o) => [o.label, o.detail]), [
  ['same', 'server'], ['semantic', undefined], ['builtin', undefined],
])
let semanticCalls = 0
const semanticSource = lspCompletionSource({
  isReady: () => true,
  completionList: async () => {
    semanticCalls++
    return { items: [{ label: 'playground', kind: 9, sortText: '0playground' }], isIncomplete: false }
  },
} as unknown as DawnLspClient, staticCompletions, dawnCompletions)
const useState = EditorState.create({ doc: 'use pl' })
const useResult = await semanticSource(new CompletionContext(useState, useState.doc.length, false))
expect('LSP handles and orders use completion absent from static source', [
  semanticCalls, useResult?.options[0].label, useResult?.options[0].sortText,
], [1, 'playground', '0playground'])
const rejectedSemanticSource = lspCompletionSource({
  isReady: () => true,
  completionList: async () => { throw new Error('timed out') },
} as unknown as DawnLspClient, staticCompletions, dawnCompletions)
const staticFallbackState = EditorState.create({ doc: 'fn solo() -> Int = so' })
const staticFallback = await rejectedSemanticSource(new CompletionContext(
  staticFallbackState,
  staticFallbackState.doc.length,
  false,
))
expect('semantic completion failure returns static completion',
  staticFallback?.options.some((item) => item.label === 'solo'), true)

// ---- std names the buffer has not imported (docs/lsp-auto-import-design.md) ----
{
  const doc = '# Head.\n\npub fn main() -> Unit !io = tri'
  const state = EditorState.create({ doc })
  const edit = { range: { start: { line: 2, character: 0 }, end: { line: 2, character: 0 } }, newText: 'use std/str\n\n' }
  const option = completionOf({ label: 'str.trim', kind: 3, additionalTextEdits: [edit] })!
  let dispatched: any = null
  const view = { state, dispatch: (spec: any) => { dispatched = spec } } as unknown as EditorView
  ;(option.apply as (v: EditorView, c: typeof option, from: number, to: number) => void)(
    view, option, doc.length - 3, doc.length)
  const after = state.update(dispatched).state
  expect('an auto-import item inserts its name and its use line in one transaction', after.doc.toString(),
    '# Head.\n\nuse std/str\n\npub fn main() -> Unit !io = str.trim')
  expect('the cursor lands after the inserted name', after.selection.main.head, after.doc.length)
  const plain = completionOf({ label: 'trim', kind: 3, insertText: 'trim' })!
  expect('an item without edits keeps its plain apply', plain.apply, 'trim')

  // an incomplete list is asked for again as the word grows: no validFor
  const ctx = new CompletionContext(EditorState.create({ doc: 'pub fn main() -> Unit = (' }), 25, false)
  const incomplete = lspCompletionSource({
    isReady: () => true,
    completionList: async () => ({ items: [{ label: 'let', kind: 14 }], isIncomplete: true }),
  } as unknown as DawnLspClient, staticCompletions, dawnCompletions)
  const whole = lspCompletionSource({
    isReady: () => true,
    completionList: async () => ({ items: [{ label: 'let', kind: 14 }], isIncomplete: false }),
  } as unknown as DawnLspClient, staticCompletions, dawnCompletions)
  expect('an incomplete server list is not reused, a whole one is', [
    (await incomplete(ctx))?.validFor === undefined, (await whole(ctx))?.validFor !== undefined,
  ], [true, true])
}

// ---- fake gateway: handshake, serialized Full sync and stale suppression ----
class FakeSocket implements LspSocket {
  readyState = 0
  protocol = ''
  onopen: (() => void) | null = null
  onmessage: ((event: { data: unknown }) => void) | null = null
  onerror: (() => void) | null = null
  onclose: (() => void) | null = null
  readonly sent: Record<string, any>[] = []

  constructor(readonly requestedProtocol: string) {}

  open() {
    this.readyState = 1
    this.protocol = this.requestedProtocol
    this.onopen?.()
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

// LSPClient settles a response through a few promise hops; a timer turn outlasts them
const tick = () => new Promise<void>((resolve) => setTimeout(resolve, 0))
let socket!: FakeSocket
const client = new DawnLspClient(
  'ws://example.test/api/lsp',
  (_url, protocol) => (socket = new FakeSocket(protocol)),
  () => 0,
)
const published: string[] = []
client.onDiagnostics((event) => published.push(event.text))
client.start('first')
socket.open()
expect('requested fixed subprotocol', socket.requestedProtocol, DAWN_LSP_PROTOCOL)
expect('initialize is first', socket.sent[0].method, 'initialize')
socket.receive({ id: socket.sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
await tick()
expect('fixed initialize/open sequence', socket.sent.slice(1).map((m) => m.method), [
  'initialized', 'textDocument/didOpen',
])
expect('didOpen fixed URI', socket.sent[2].params.textDocument.uri, DAWN_LSP_URI)

client.update('second')
expect('change waits for prior diagnostics', socket.sent.filter((m) => m.method === 'textDocument/didChange').length, 0)
socket.receive({
  method: 'textDocument/publishDiagnostics',
  params: { uri: DAWN_LSP_URI, diagnostics: [] },
})
expect('stale diagnostics discarded', published, [])
await tick()
expect('latest Full sync follows stale diagnostics', socket.sent.at(-1)?.params.contentChanges, [{ text: 'second' }])
socket.receive({
  method: 'textDocument/publishDiagnostics',
  params: { uri: DAWN_LSP_URI, diagnostics: [] },
})
expect('current diagnostics published once', published, ['second'])

const completion = client.completion(3)
await tick()
const completionRequest = socket.sent.at(-1)!
expect('completion sees diagnosed snapshot', [completionRequest.method, completionRequest.params.position], [
  'textDocument/completion', { line: 0, character: 3 },
])
socket.receive({ id: completionRequest.id, result: [{ label: 'semantic', kind: 3 }] })
expect('completion response', (await completion).map((item) => item.label), ['semantic'])

const oldDefinition = client.definition(0).then(() => 'resolved', () => 'rejected')
await tick()
const oldDefinitionRequest = socket.sent.at(-1)!
const currentDefinition = client.definition(1)
await tick()
const currentDefinitionRequest = socket.sent.at(-1)!
socket.receive({ id: currentDefinitionRequest.id, result: [] })
expect('latest same-buffer definition resolves', await currentDefinition, [])
socket.receive({ id: oldDefinitionRequest.id, result: [] })
expect('out-of-order older definition is rejected', await oldDefinition, 'rejected')

// ---- signature help (docs/play-lsp-client-design.md, cut 3) ----
{
  const sig = client.signatureHelp(3)
  await tick()
  const request = socket.sent.at(-1)!
  expect('signature help asks for a position of the diagnosed snapshot', [request.method, request.params], [
    'textDocument/signatureHelp',
    { textDocument: { uri: DAWN_LSP_URI }, position: { line: 0, character: 3 } },
  ])
  socket.receive({ id: request.id, result: {
    signatures: [{
      label: 'fn f(a: Int, b: Int) -> Int',
      parameters: [{ label: [5, 11] }, { label: [13, 19] }, { label: [13, 99] }, { label: [9, 5] }, { label: 'b' }],
      documentation: { kind: 'markdown', value: 'Adds.' },
    }],
    activeSignature: 0,
    activeParameter: 1,
  } })
  const help = await sig
  expect('signature help keeps the label, in-range offsets, active index and doc', help, {
    label: 'fn f(a: Int, b: Int) -> Int',
    parameters: [[5, 11], [13, 19]],
    active: 1,
    doc: { kind: 'markdown', value: 'Adds.' },
  })
  expect('the active parameter is cut out of the label', signatureParts(help!),
    ['fn f(a: Int, ', 'b: Int', ') -> Int'])
  expect('no active index shows the label whole', signatureParts({ ...help!, active: null }),
    ['fn f(a: Int, b: Int) -> Int', '', ''])
  expect('an active index past the parameters shows the label whole',
    signatureParts({ ...help!, active: 5 }), ['fn f(a: Int, b: Int) -> Int', '', ''])
  expect('a null or malformed reply is no signature help',
    [signatureHelpOf(null), signatureHelpOf({}), signatureHelpOf({ signatures: [] }),
      signatureHelpOf({ signatures: [{ label: '' }] }), signatureHelpOf({ signatures: [{ label: 7 }] })],
    [null, null, null, null, null])
  expect('a bare-string doc is read', signatureHelpOf({ signatures: [{ label: 'f()', documentation: 'x' }] })?.doc, 'x')

  const typed = (insert: string, userEvent: string) => {
    const state = EditorState.create({ doc: 'f' })
    const tr = state.update({ changes: { from: 1, insert }, userEvent })
    return typedSignatureTrigger({ docChanged: true, transactions: [tr] } as never)
  }
  expect('typing ( or , opens signature help', [typed('(', 'input.type'), typed(',', 'input.type')], [true, true])
  expect('other typing and non-input changes do not',
    [typed('x', 'input.type'), typed('(', 'undo'), typed('(', 'input.paste')], [false, false, false])
}

// ---- references (docs/play-lsp-client-design.md, cut 4) ----
{
  const refs = client.references(3)
  await tick()
  const request = socket.sent.at(-1)!
  expect('references ask for a position of the diagnosed snapshot, declaration included', [request.method, request.params], [
    'textDocument/references',
    {
      textDocument: { uri: DAWN_LSP_URI },
      position: { line: 0, character: 3 },
      context: { includeDeclaration: true },
    },
  ])
  const at = (line: number, from: number, to: number) => ({
    uri: DAWN_LSP_URI, range: { start: { line, character: from }, end: { line, character: to } },
  })
  socket.receive({ id: request.id, result: [at(0, 0, 1), 'bad', at(0, 0, 1)] })
  expect('references drop what is not a location', (await refs).length, 2)

  const text = 'let x = 1\n  x + x\n'
  expect('reference rows are sorted, deduplicated and carry line, column and the trimmed line',
    referenceRows(text, [at(1, 6, 7), at(0, 4, 5), at(1, 2, 3), at(0, 4, 5),
      { uri: 'file:///etc/passwd', range: at(0, 0, 1).range }]),
    [
      { from: 4, to: 5, line: 1, column: 5, snippet: 'let x = 1' },
      { from: 12, to: 13, line: 2, column: 3, snippet: 'x + x' },
      { from: 16, to: 17, line: 2, column: 7, snippet: 'x + x' },
    ])
  expect('a long line is cut in the row', referenceRows('x' + ' y'.repeat(100), [at(0, 0, 1)])[0].snippet.length, 121)
  expect('no locations, no rows', referenceRows(text, []), [])
}

// ---- rename (docs/play-lsp-client-design.md, cut 5) ----
{
  const renamed = client.rename(4, 'y')
  await tick()
  const request = socket.sent.at(-1)!
  expect('rename asks for a position of the diagnosed snapshot and the new name', [request.method, request.params], [
    'textDocument/rename',
    { textDocument: { uri: DAWN_LSP_URI }, position: { line: 0, character: 4 }, newName: 'y' },
  ])
  const edit = (line: number, from: number, to: number, newText: string) => ({
    range: { start: { line, character: from }, end: { line, character: to } }, newText,
  })
  socket.receive({ id: request.id, result: { changes: { [DAWN_LSP_URI]: [edit(0, 4, 5, 'y'), 'bad'] } } })
  expect('rename keeps the edits of the buffer and drops what is not an edit', (await renamed)?.length, 1)

  const refused = client.rename(4, 'y')
  await tick()
  socket.receive({ id: socket.sent.at(-1)!.id, error: { code: -32803, message: 'declared outside this project' } })
  expect('a refusal rejects with the server reason', await refused.then(() => 'resolved', (e: Error) => e.message),
    'declared outside this project')

  const text = 'let x = 1\n  x + x\n'
  expect('rename edits become sorted changes', renameChanges(text, [edit(1, 6, 7, 'yy'), edit(0, 4, 5, 'yy'), edit(1, 2, 3, 'yy')]), [
    { from: 4, to: 5, insert: 'yy' },
    { from: 12, to: 13, insert: 'yy' },
    { from: 16, to: 17, insert: 'yy' },
  ])
  expect('overlapping edits apply nothing', renameChanges(text, [edit(0, 4, 6, 'a'), edit(0, 5, 7, 'b')]), null)
  expect('a reversed range applies nothing', renameChanges(text, [edit(0, 5, 4, 'a')]), null)
  expect('no edits apply nothing', renameChanges(text, []), null)
  expect('too many edits apply nothing', renameChanges(text, Array.from({ length: 1001 }, () => edit(0, 0, 0, 'a'))), null)
}

const inlay = client.inlayHints(0, 6)
await tick()
const inlayRequest = socket.sent.at(-1)!
expect('inlay hints ask for a range of the diagnosed snapshot', [inlayRequest.method, inlayRequest.params], [
  'textDocument/inlayHint',
  { textDocument: { uri: DAWN_LSP_URI }, range: { start: { line: 0, character: 0 }, end: { line: 0, character: 6 } } },
])
socket.receive({ id: inlayRequest.id, result: [
  { position: { line: 0, character: 3 }, label: ': Int', kind: 1 },
  { position: 'bad', label: ': Int' },
] })
expect('inlay hint response keeps the well-formed hints', await inlay, [
  { position: { line: 0, character: 3 }, label: ': Int', kind: 1 },
])

{
  // a server that offered no legend is never asked for tokens
  const before = socket.sent.length
  expect('no legend: no tokens and no request', [await client.semanticTokens(0, 6), socket.sent.length], [[], before])
  expect('no legend was taken from an empty capability set', client.semanticLegend, null)
}
{
  let semanticSocket!: FakeSocket
  const semanticClient = new DawnLspClient(
    'ws://example.test/api/lsp',
    (_url, protocol) => (semanticSocket = new FakeSocket(protocol)),
    () => 0,
  )
  semanticClient.start('let ab = f(1)')
  semanticSocket.open()
  semanticSocket.receive({ id: semanticSocket.sent[0].id, result: { capabilities: { textDocumentSync: 1,
    semanticTokensProvider: { legend: { tokenTypes: ['variable', 'function'], tokenModifiers: ['declaration'] }, range: true },
  } } })
  await tick()
  semanticSocket.receive({ method: 'textDocument/publishDiagnostics', params: { uri: DAWN_LSP_URI, diagnostics: [] } })
  const pending = semanticClient.semanticTokens(4, 13)
  await tick()
  const request = semanticSocket.sent.at(-1)!
  expect('semantic tokens ask for a range of the diagnosed snapshot', [request.method, request.params], [
    'textDocument/semanticTokens/range',
    { textDocument: { uri: DAWN_LSP_URI }, range: { start: { line: 0, character: 4 }, end: { line: 0, character: 13 } } },
  ])
  semanticSocket.receive({ id: request.id, result: { data: [0, 4, 2, 0, 1, 0, 5, 1, 1, 0] } })
  expect('the reply decodes against the legend initialize gave', (await pending).map((t) => [t.from, t.to, t.type, t.modifiers]), [
    [4, 6, 'variable', ['declaration']], [9, 10, 'function', []],
  ])
  const malformed = semanticClient.semanticTokens(0, 13)
  await tick()
  semanticSocket.receive({ id: semanticSocket.sent.at(-1)!.id, result: { data: [0, -1, 2, 0, 0] } })
  expect('a malformed reply draws nothing', await malformed, [])
  semanticClient.stop()
  expect('a stopped connection forgets its legend', semanticClient.semanticLegend, null)
}

// ---- completion docs (docs/lsp-hover-design.md §D7) ----
{
  const data = { uri: DAWN_LSP_URI, module: 'std/list' }
  const withDoc = completionOf({ label: 'reverse', kind: 3, detail: 'fn reverse', data }, client)
  const keyword = completionOf({ label: 'let', kind: 14 }, client)
  expect('an item with data gets a lazy info pane, one without gets none', [
    typeof withDoc?.info, keyword != null && 'info' in keyword,
  ], ['function', false])
  // the list never asked for a doc: only selecting the item does
  expect('no resolve was sent with the list', socket.sent.some((m) => m.method === 'completionItem/resolve'), false)
  const doc = client.completionDoc({ label: 'reverse', kind: 3, detail: 'fn reverse', sortText: '1reverse', data })
  await tick()
  const resolveRequest = socket.sent.at(-1)!
  expect('resolve sends the item back with only what the server reads', [resolveRequest.method, resolveRequest.params], [
    'completionItem/resolve', { label: 'reverse', kind: 3, data },
  ])
  socket.receive({ id: resolveRequest.id, result: {
    label: 'reverse', kind: 3, data,
    documentation: { kind: 'markdown', value: 'A reversed copy; see [`map`](file:///srv/std/list.dawn#L65,8).' },
  } })
  const markdown = await doc
  expect('resolve preserves documentation kind', markdown, { kind: 'markdown', value: 'A reversed copy; see [`map`](file:///srv/std/list.dawn#L65,8).' })
  expect('the source-text helper keeps Markdown intact',
    completionInfoText(markdown), 'A reversed copy; see [`map`](file:///srv/std/list.dawn#L65,8).')
  // a list with LSP 3.17 defaults: items without data of their own take the list's
  const listed = client.completion(3)
  await tick()
  const listRequest = socket.sent.at(-1)!
  socket.receive({ id: listRequest.id, result: {
    isIncomplete: false,
    itemDefaults: { data: { uri: DAWN_LSP_URI } },
    items: [{ label: 'reverse', kind: 3 }, { label: 'list', kind: 9, data }],
  } })
  expect('list defaults fill in data an item lacks, and leave its own', (await listed).map((item) => item.data), [
    { uri: DAWN_LSP_URI }, data,
  ])
  // the list says whether it is whole, and an item keeps the use line it needs
  const edited = client.completionList(3)
  await tick()
  const editedRequest = socket.sent.at(-1)!
  const useEdit = { range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } }, newText: 'use std/str\n' }
  socket.receive({ id: editedRequest.id, result: {
    isIncomplete: true,
    items: [{ label: 'str.trim', kind: 3, additionalTextEdits: [useEdit, { range: 'bad', newText: 'x' }] }],
  } })
  const editedList = await edited
  expect('isIncomplete and additionalTextEdits are read off the list', [
    editedList.isIncomplete, editedList.items[0].additionalTextEdits,
  ], [true, [useEdit]])
  const none = completionInfo(client, { label: 'plain', kind: 3, data })
  await tick()
  const noneRequest = socket.sent.at(-1)!
  socket.receive({ id: noneRequest.id, result: { label: 'plain', kind: 3, data } })
  expect('an item without a doc shows no info pane', await none, null)
}

const staleHover = client.hover(0).then(() => 'resolved', () => 'rejected')
await tick()
const hoverRequest = socket.sent.at(-1)!
client.update('third')
socket.receive({ id: hoverRequest.id, result: { contents: 'old' } })
expect('edited buffer rejects stale query response', await staleHover, 'rejected')
client.stop()

const retrySockets: FakeSocket[] = []
const retryClient = new DawnLspClient(
  'ws://example.test/api/lsp',
  (_url, protocol) => {
    const retrySocket = new FakeSocket(protocol)
    retrySockets.push(retrySocket)
    return retrySocket
  },
  () => 0,
)
retryClient.start('retry')
retrySockets[0].onerror?.()
await new Promise((resolve) => setTimeout(resolve, 0))
expect('disconnect gets one reconnect', retrySockets.length, 2)
retrySockets[1].onerror?.()
await new Promise((resolve) => setTimeout(resolve, 0))
expect('second disconnect stays fallback', [retrySockets.length, retryClient.status], [2, 'fallback'])
retryClient.stop()

// ---- versioned diagnostics: a stale publish is discarded, not adopted ----
let versionSocket!: FakeSocket
const versionClient = new DawnLspClient(
  'ws://example.test/api/lsp',
  (_url, protocol) => (versionSocket = new FakeSocket(protocol)),
  () => 0,
)
const versionEvents: [string, string[]][] = []
versionClient.onDiagnostics((event) => versionEvents.push([
  event.text, event.diagnostics.map((item) => item.message),
]))
versionClient.start('AAA')
versionSocket.open()
versionSocket.receive({ id: versionSocket.sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
await tick()
const openVersion = versionSocket.sent.at(-1)!.params.textDocument.version
versionSocket.receive({
  method: 'textDocument/publishDiagnostics',
  params: { uri: DAWN_LSP_URI, version: openVersion, diagnostics: [] },
})
versionClient.update('BBB')
await tick()
const changeVersion = versionSocket.sent.at(-1)!.params.textDocument.version
expect('each sync carries its own document version', changeVersion > openVersion, true)
// The buffer is BBB and its sync is in flight, but the notification answers
// AAA's version: pairing by arrival order alone would show AAA's error on BBB.
versionSocket.receive({
  method: 'textDocument/publishDiagnostics',
  params: {
    uri: DAWN_LSP_URI,
    version: openVersion,
    diagnostics: [{
      range: { start: { line: 0, character: 0 }, end: { line: 0, character: 3 } },
      message: 'belongs to AAA',
    }],
  },
})
versionSocket.receive({
  method: 'textDocument/publishDiagnostics',
  params: { uri: DAWN_LSP_URI, version: changeVersion, diagnostics: [] },
})
expect('a stale version is discarded and the matching one is published', versionEvents, [
  ['AAA', []], ['BBB', []],
])
versionClient.stop()

// ---- the reconnect budget is per healthy connection, not per round-trip ----
const settle = async () => { await new Promise((resolve) => setTimeout(resolve, 0)) }
async function reachReady(target: FakeSocket) {
  target.open()
  target.receive({ id: target.sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
  await tick()
}
async function reachDiagnostics(target: FakeSocket) {
  await reachReady(target)
  target.receive({
    method: 'textDocument/publishDiagnostics',
    params: { uri: DAWN_LSP_URI, diagnostics: [] },
  })
}
const budgetSockets: FakeSocket[] = []
const budgetClient = new DawnLspClient(
  'ws://example.test/api/lsp',
  (_url, protocol) => {
    const budgetSocket = new FakeSocket(protocol)
    budgetSockets.push(budgetSocket)
    return budgetSocket
  },
  () => 0,
  3000,
  60000,
)
budgetClient.start('budget')
await reachDiagnostics(budgetSockets[0])
budgetSockets[0].onerror?.()
await settle()
expect('the first drop spends the one reconnect', budgetSockets.length, 2)
await reachDiagnostics(budgetSockets[1])
budgetSockets[1].onerror?.()
await settle()
expect('a diagnostics round-trip does not refill the reconnect budget', [
  budgetSockets.length, budgetClient.status,
], [2, 'fallback'])
budgetClient.stop()

const refillSockets: FakeSocket[] = []
const refillClient = new DawnLspClient(
  'ws://example.test/api/lsp',
  (_url, protocol) => {
    const refillSocket = new FakeSocket(protocol)
    refillSockets.push(refillSocket)
    return refillSocket
  },
  () => 0,
  3000,
  0,
)
refillClient.start('refill')
await reachReady(refillSockets[0])
refillSockets[0].onerror?.()
await settle()
await reachReady(refillSockets[1])
refillSockets[1].onerror?.()
await settle()
expect('a connection held past the threshold earns the budget back', refillSockets.length, 3)
refillSockets[2].onerror?.()
await settle()
expect('a connection that never became ready earns nothing back', [
  refillSockets.length, refillClient.status,
], [3, 'fallback'])
refillClient.stop()

const blackholeSockets: FakeSocket[] = []
const blackholeClient = new DawnLspClient(
  'ws://example.test/api/lsp',
  (_url, protocol) => {
    const blackholeSocket = new FakeSocket(protocol)
    blackholeSockets.push(blackholeSocket)
    return blackholeSocket
  },
  () => 0,
  1,
)
blackholeClient.start('blackhole')
const blackholeDeadline = Date.now() + 1000
while ((blackholeSockets.length !== 2 || blackholeClient.status !== 'fallback')
  && Date.now() < blackholeDeadline) {
  await new Promise((resolve) => setTimeout(resolve, 1))
}
expect('CONNECTING blackhole retries once then falls back', [
  blackholeSockets.length, blackholeClient.status,
], [2, 'fallback'])
blackholeClient.stop()

// ---- the session core is LSPClient: what it adds to the old wire behaviour ----
{
  let coreSocket!: FakeSocket
  const core = new DawnLspClient(
    'ws://example.test/api/lsp',
    (_url, protocol) => (coreSocket = new FakeSocket(protocol)),
    () => 0,
  )
  const coreEvents: string[] = []
  core.onDiagnostics((event) => coreEvents.push(event.text))
  core.start('A')
  coreSocket.open()
  coreSocket.receive({ id: coreSocket.sent[0].id, result: { capabilities: { textDocumentSync: 1 } } })
  await tick()
  const diag = (version: number) => coreSocket.receive({
    method: 'textDocument/publishDiagnostics', params: { uri: DAWN_LSP_URI, version, diagnostics: [] },
  })
  expect('the first document is version 1', coreSocket.sent.at(-1)?.params.textDocument.version, 1)
  // a request the server makes of the client is answered, not left hanging
  coreSocket.receive({ id: 77, method: 'workspace/configuration', params: { items: [] } })
  await tick()
  expect('a server request gets method-not-found', coreSocket.sent.at(-1), {
    jsonrpc: '2.0', id: 77, error: { code: -32601, message: 'Method not implemented' },
  })
  // A -> B -> A while version 1 is in flight: the last text equals the one
  // already sent, and still needs a version of its own
  core.update('B')
  core.update('A')
  diag(1)
  await tick()
  const resend = coreSocket.sent.at(-1)!
  expect('an edit undone in flight is sent again as its own version', [resend.method, resend.params.textDocument.version, resend.params.contentChanges], [
    'textDocument/didChange', 2, [{ text: 'A' }],
  ])
  diag(2)
  expect('the diagnostics for the resend are published', coreEvents, ['A'])
  // a request in flight when the socket drops fails at once, not at its deadline
  const hanging = core.definition(0, 60000).then(() => 'resolved', () => 'rejected')
  await tick()
  coreSocket.onclose?.()
  expect('a request in flight is rejected when the connection drops', await hanging, 'rejected')
  expect('and the client is back to fallback', core.status, 'fallback')
  core.stop()
  // the client's own editor extension and the sanitizer it carries
  expect('the session exposes the LSPClient plugin for views', Array.isArray(core.extension()), true)
}

fails += await comparePaneTests(expect)
fails += compileViewTests(expect)
fails += await docRenderTests(expect)
fails += sanitizeTests(expect)
fails += panesTests(expect)
fails += draftTests(expect)
fails += await routeTests(expect)
fails += await routeWiringTests(expect)

console.log(fails === 0 ? 'ALL PASS' : `${fails} FAILURES`)
process.exit(fails === 0 ? 0 : 1)
