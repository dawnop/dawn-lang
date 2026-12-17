# packages/sha2

SHA-256 (FIPS 180-4) and HMAC-SHA256 (RFC 2104 / FIPS 198-1) in pure Dawn,
with raw-byte and hex helpers plus constant-trip-count MAC comparison.

```dawn
use sha2/sha256
use sha2/hmac

let raw = sha256.digest(bytes)                    # 32 raw bytes
let one = sha256.hex(bytes)                       # 64 lower-case hex digits
let d = sha256.new() |> sha256.update(a) |> sha256.update(b)
let both_raw = sha256.finish_bytes(d)             # 32 raw bytes of a then b
let both = sha256.finish(d)                       # 64 lower-case hex digits

let mac = hmac.hmac_sha256(key, msg)              # 32 raw bytes
let mac_hex = hmac.hmac_sha256_hex(key, msg)      # 64 lower-case hex digits
let ok = hmac.equal(mac, expected)                # no early exit on mismatch
```

`Digest` is an opaque, immutable value: `update` answers a new one, and
`finish` / `finish_bytes` do not consume it, so feeding can go on afterwards.

`hmac.equal` walks `max(len(a), len(b))` bytes without short-circuiting on a
byte or length mismatch; pure Dawn has no compiler or JIT optimization barrier,
so this removes algorithmic early exit rather than promising hardware-level
timing resistance.

It is not fast, about 25 to 30 MB/s on either backend; the header of
`src/sha256.dawn` has the numbers.

Changes between versions: [CHANGELOG.md](CHANGELOG.md).
