# json changelog

Newest first. The manifest name carries the major from 2.0.0 on (`json2`,
`json3`); consumers keep `use json/...` by aliasing the dependency as `json`.

## 3.0.0

- **Breaking:** the package identity is `json3`. `value.JsonErrorKind` gains
  `Duplicate(name: String)`, and `parser.parse` gains a trailing defaulted
  parameter `duplicates: Duplicates = LastWins` (`pub type Duplicates =
  LastWins | Reject`).
- Direct calls `parse(input)` keep `LastWins` behavior (RFC 8259 /
  JSONTestSuite). Exhaustive matches over `JsonErrorKind` must add a
  `Duplicate(_)` arm, and callers passing `parse` as a function value must
  account for the second parameter.
- Under `duplicates = Reject`, repeated object member names (compared after
  string unescaping, scoped per object) fail in a single linear pass reusing
  the object accumulator map, returning `Duplicate(key)` at the opening quote
  code-point offset of the second key and truncating `message` to at most 64
  characters of `key`.
- Fixed the misleading header comment in `src/render.dawn` to clarify that
  `render` is the canonical compact JSON encoder rather than derived `Show`.
- See [the migration guide](MIGRATION.md) for the downstream dependency bump.

## 2.0.2 (2026-10-05)

A number error's `message` quotes at most the first 64 characters of the
literal, then `...`. It used to quote the whole literal, so a megabyte of
digits came back as a megabyte of error text to whoever the message was
shown to. `NumberRange` still carries the whole literal.

## 2.0.1 (2026-10-03)

Doc comments on the remaining public declarations. No behaviour change.

## 2.0.0 (2026-08-11)

Next major, published as `json2`: errors are a `JsonError` with a
`JsonErrorKind` and an offset rather than a string.

## 1.0.0 (2026-07-22)

The library backend-dawn had vendored, adopted as a package so that its four
copies became one ([`docs/package-design.md`](../../docs/package-design.md),
in Chinese).
