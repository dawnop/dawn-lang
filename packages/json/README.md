# packages/json

A JSON (RFC 8259) parser and renderer in pure Dawn that keeps integers exact and reports errors a caller can branch on.

The package identity is `json3` 3.0.0; keep the `json` dependency alias so imports stay `use json/...`.

```dawn
use json/parser.{parse, Reject}
use json/render.{render}
use json/value.{error_text}

fn reformat(text: String) -> String =
  match parse(text, duplicates = Reject) {
    Ok(j) -> render(j)
    Err(e) -> error_text(e)
  }
```

## Contract

- A number with no `.`, `e` or `E` is a `JInt`, so ids, money in minor units
  and epoch milliseconds above 2^53 are not rounded; any other number is a
  `JNum`. An integer wider than 64 bits is a `NumberRange` error that carries
  the literal; its `message` quotes only the first 64 characters of it.
- Objects keep insertion order. `render` is the canonical compact RFC 8259 JSON
  encoder (do not use derived `Show`, which formats Dawn ADT constructors).
- `parse(input, duplicates = LastWins)` defaults to `LastWins` (RFC 8259 /
  JSONTestSuite). Pass `duplicates = Reject` to reject repeated object member
  names (compared after string unescaping, scoped per object) in a single pass
  with `Duplicate(name)` at the second key's opening quote; `message` quotes at
  most 64 characters of `name`.
- `parse` never panics. A `JsonError` has a `kind` to branch on (`Syntax`,
  `Truncated`, `Trailing`, `Depth`, `NumberRange`, `Duplicate`), a code-point
  `offset` and a `message`; nesting deeper than `MAX_DEPTH` (512) is a `Depth`
  error.
- `json/lexer` is public because the parser imports it; callers do not need it.

Changes between versions: [CHANGELOG.md](CHANGELOG.md). Migration guide: [MIGRATION.md](MIGRATION.md).
