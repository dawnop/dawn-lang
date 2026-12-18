# Migrate to json 3

The manifest identity is `json3` 3.0.0. Keep the `json` dependency alias so
imports remain `use json/...`. Upgrade the URL/subdir dependency, version,
content hash, and lockfile entry together.

## What changed

1. `value.JsonErrorKind` adds `Duplicate(name: String)`. Any exhaustive `match`
   over `JsonErrorKind` must add a `Duplicate(_)` branch.
2. `parser.parse` gains a trailing defaulted parameter:
   `parse(input: String, duplicates: Duplicates = LastWins) -> Result[Json, JsonError]`,
   where `pub type Duplicates = LastWins | Reject`.
   - Direct calls `parse(text)` compile unchanged and preserve `LastWins`
     (RFC 8259 / JSONTestSuite).
   - Callers passing `parse` as a first-class function value must supply both
     arguments or wrap it in `s => parse(s)`.
   - Pass `parse(text, duplicates = Reject)` to reject repeated object member
     names (compared after string unescaping, scoped per object) in a single
     pass.

## dawnop-site

In a separate upgrade after the formal toolchain release, bump the dependency
identity to `json3` 3.0.0 along with its URL tag/hash and lockfile entry
(keeping the `json` alias). Replace the custom two-pass
`reject_duplicate_members` helper with `parse(text, duplicates = Reject)` and
match `Duplicate(name)` directly. This change does not edit or release
dawnop-site.
