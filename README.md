<p align="center">
  <a href="https://dawnlang.org">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="site/assets/logo-white.svg">
      <img src="site/assets/logo.svg" width="180" alt="Dawn">
    </picture>
  </a>
</p>

<div align="center">

# Dawn

</div>

<p align="center">
  <em>A small, elegant functional language: immutable data, algebraic data types,
  effects written into the type signature.</em>
</p>

<p align="center">
  <a href="https://github.com/dawnlang-org/dawn-lang/actions/workflows/ci.yml"><img
    src="https://img.shields.io/github/actions/workflow/status/dawnlang-org/dawn-lang/ci.yml?branch=main&amp;label=CI"
    alt="CI"></a>
  <a href="https://github.com/dawnlang-org/dawn-lang/releases"><img
    src="https://img.shields.io/github/v/release/dawnlang-org/dawn-lang" alt="Latest release"></a>
  <a href="LICENSE"><img
    src="https://img.shields.io/github/license/dawnlang-org/dawn-lang" alt="License"></a>
  <a href="https://dawnlang.org"><img
    src="https://img.shields.io/badge/website-dawnlang.org-4F46E5" alt="Website"></a>
  <a href="https://dawnlang.org/playground.html"><img
    src="https://img.shields.io/badge/playground-try%20it-7C3AED" alt="Playground"></a>
  <a href="https://marketplace.visualstudio.com/items?itemName=dawnop.dawn-lang"><img
    src="https://img.shields.io/badge/VS%20Code-marketplace-007ACC"
    alt="VS Code extension"></a>
  <img src="https://img.shields.io/badge/backends-JVM%20%7C%20C%20%7C%20cuTile-DB2777"
    alt="Backends: JVM, C and cuTile">
</p>

*[中文版](README.zh-CN.md)*

Dawn is a small functional language: immutable data, algebraic data types with
exhaustive matching, and effects in the type signature. Its self-hosted compiler
emits JVM bytecode or C, held to one answer by differential tests. GPU kernels are
ordinary Dawn functions lowered to CUDA Tile IR.

```dawn run
type Shape =
  | Circle(r: Float)
  | Rect(w: Float, h: Float)

fn area(s: Shape) -> Float =
  match s {
    Circle(r)  -> 3.14159 * r * r
    Rect(w, h) -> w * h
  }

pub fn main() -> Unit !io =
  [Circle(1.0), Rect(2.0, 3.0)]
    |> map(area)
    |> fold(0.0, (a, x) => a + x)
    |> t => println("total: ${t}")
```

## GPU: FlashAttention in 18 lines

```dawn
fn flash_attn[D: FloatDtype, A: FloatDtype + ScalarDtype](q: Param[D], k: Param[D], v: Param[D], o: Param[A], scale: Param[A], dt: Dtype[D], math: FaNumerics[A], tail_n: Int = 0) -> Unit !Dev = {
  let tq = load_cell(q)
  let rows = tile_shape(tq)[0]
  var m: Tile[A] = full([rows, 1], math.neg_inf)
  var l: Tile[A] = full([rows, 1], math.zero)
  var acc = zeros(o)
  for j in d_range(idx_const(0), blocks_of(k, 1)) {
    let s: Tile[A] = mma(tq, load_at(k, [j]).transpose(), 0.0) * scalar(scale)
    let scores = fa_tail_scores(s, j, tail_n, math)
    let m_new = max(m, reduce_max(scores, keepdims = true))
    let p = fa_exp(math, scores - m_new)
    let alpha = fa_exp(math, m - m_new)
    l = l * alpha + reduce_sum(p, keepdims = true)
    acc = mma(p.to(dt), load_at(v, [j]), acc * alpha)
    m = m_new
  }
  store_cell(o, fa_divide(math, acc, l))
}
```

`flash_attn` is an ordinary `!Dev` function (BF16 in, F32 accumulation and output)
that the cuTile backend lowers straight to CUDA Tile IR. The same host program checks
it against a GPU-free interpreter and verifies it on a real NVIDIA GPU.

[Open in the Playground and inspect the Tile IR](https://dawnlang.org/playground.html?sample=flash_attn&view=tile) · [GPU overview](https://dawnlang.org/gpu.html) · [design notes](docs/tile-backend-design.md)

## Highlights

- **Effects are in the type.** Functions are pure by default and IO needs `!io`. You
  declare named effects with `effect` and answer them with `with handle`;
  the tier's internal consumers are in this repository (`std/io`, `std/gpu`, `std/mem`).
  ([spec §6.5](docs/spec.md))
- **Two peer backends, one answer.** A differential corpus runs every program on the JVM
  and C backends and compares stdout, stderr and exit code on every push; the self-hosted
  chain must reach a byte-identical fixpoint, B == C. ([docs/bootstrap.md](docs/bootstrap.md))
- **No GC and no malloc on native.** Perceus reference counting with reuse analysis
  infers ownership, cutting peak RSS by 94% on the compiler front end running
  `checker.dawn`. ([docs/perceus-design.md](docs/perceus-design.md))
- **Traits and collections in Dawn.** Traits have conditional impls and associated
  types; `Map`, `Set` and `List` are HAMTs and a pvec written in pure Dawn. Unicode
  tables, Schubfach float printing, narrow floats and strict UTF-8 belong to the
  language, not the host. ([docs/trait.md](docs/trait.md))
- **What is absent.** No null, inheritance, macros, async, user-defined operators or
  mutable references; recoverable errors use `Result` and `?`.
  ([docs/design.en.md](docs/design.en.md))

## Install

Native, Linux x86_64 only: one static executable with `std` and the C runtime
embedded. The installer verifies every file of the tag before installing.

```bash
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) ;;
  *) printf '%s\n' 'Unsupported platform: native requires Linux x86_64.' >&2; exit 1 ;;
esac
release=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/dawnlang-org/dawn-lang/releases/latest)
tag=${release##*/}  # Or set a fixed tag, such as v0.104.0.
base=https://github.com/dawnlang-org/dawn-lang/releases/download/$tag
curl -fsSLO $base/dawnc-linux-x86_64
curl -fsSLO $base/dawnc-linux-x86_64.sha256
curl -fsSLO $base/dawn-toolchain.json
curl -fsSLO $base/install-native.py
python3 install-native.py --tag "$tag" --from-dir . --prefix "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"

printf 'pub fn main() -> Unit !io = println("hello, dawn")\n' > hello.dawn
dawn run hello.dawn
```

Installed `dawn` uses the C backend: `run`, `build` and `test` need a C compiler. Each
release also carries `dawn-pub-api.json` and `dawn-pub-api-diff.md` (public signatures
with effects, and their change) and `native-bootstrap.json` (how the binary was built).

<details>
<summary>JVM toolchain & building from source</summary>

The JVM toolchain (JDK 21+) embeds `std`, keeps `use java` and runs wherever Java does:

```bash
release=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/dawnlang-org/dawn-lang/releases/latest)
tag=${release##*/}  # Or set a fixed tag, such as v0.104.0.
base=https://github.com/dawnlang-org/dawn-lang/releases/download/$tag
curl -fsSLO $base/dawn-selfhost.jar
curl -fsSLO $base/dawn-selfhost.jar.sha256
sha256sum -c dawn-selfhost.jar.sha256      # macOS: shasum -a 256 -c

printf 'pub fn main() -> Unit !io = println("hello, dawn")\n' > hello.dawn
java -jar dawn-selfhost.jar run hello.dawn
```

From a checkout, `./bin/dawn` (Python 3.11+) builds the compiler from current
sources on the native chain (Linux x86_64 and a C toolchain); set
`DAWN_SEED_CHAIN=jar` for JVM output or Java dependencies ([docs/bootstrap.md](docs/bootstrap.md)).

</details>

## The toolchain

```bash
dawn run myapp          # compile and run a file or a project
dawn test myapp         # run the inline test blocks
dawn build myapp -o app # a native executable (a JAR on the JVM toolchain)
dawn fmt myapp          # format in place
dawn doc myapp          # export the public API as JSON
dawn lsp                # the language server, over stdio
```

A project is a directory with `src/main.dawn`; `dawn.toml` appears once you add
dependencies. In a checkout run `./bin/dawn`, adding `DAWN_SEED_CHAIN=jar` for the JVM
backend. The VS Code extension is on the [marketplace](https://marketplace.visualstudio.com/items?itemName=dawnop.dawn-lang).

## Documentation

- [docs/tutorial.md](docs/tutorial.md): the tutorial ([Chinese](docs/tutorial.zh-CN.md))
- [docs/spec.en.md](docs/spec.en.md): the language specification
- [docs/history.md](docs/history.md): every line of work, in order
- [docs/README.md](docs/README.md): the index of the design notes (Chinese); examples are in [examples/](examples/)
- [ROADMAP.md](ROADMAP.md) and [CONTRIBUTING.md](CONTRIBUTING.md): where the work is going and how to join

## Status

Current toolchain 0.107.0. <!-- doc-check: version --> v0.107.0 is released, and source
checkouts now build with the native chain by default ([release notes](docs/v0.107.0-release-notes.en.md)).

## License

[Apache-2.0](LICENSE); third-party code in the `dawn` fat jar is listed in [NOTICE](NOTICE).
