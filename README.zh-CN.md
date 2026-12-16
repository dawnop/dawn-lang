<!-- doc-check: translation-of README.md @ 2ab9d5d87b5d02ff -->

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
  <em>一门小而优雅的函数式语言：不可变数据、代数数据类型、把效果写进类型签名。</em>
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

*[English](README.md)：英文是正本，本文是译本，`scripts/doc-check.py` 盯着两者不脱节。*

Dawn 是一门小巧的函数式语言：不可变数据、带穷尽匹配的代数数据类型，效果写进类型签名。
编译器已经自举，产出 JVM 字节码或 C，两边的答案由差分测试钉成同一个。GPU kernel 就是
普通的 Dawn 函数，降低成 CUDA Tile IR。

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

## GPU：18 行写完 FlashAttention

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

`flash_attn` 是一个普通的 `!Dev` 函数（输入 BF16，累加与输出用 F32），cuTile 后端把它
直接降低成 CUDA Tile IR。同一段宿主程序先拿不需要 GPU 的解释器核对它，再在真实的
NVIDIA GPU 上验证。

[在 Playground 打开并查看 Tile IR](https://dawnlang.org/playground.html?sample=flash_attn&view=tile) · [GPU 概览](https://dawnlang.org/gpu.html) · [设计文档](docs/tile-backend-design.md)

## 亮点

- **效果写在类型里。** 函数默认是纯的，做 IO 要写 `!io`。具名效果用 `effect` 声明、用
  `with handle` 应答，这一层的内部使用者就在本仓（`std/io`、`std/gpu`、`std/mem`）。
  （[spec §6.5](docs/spec.md)）
- **两个平级后端，同一个答案。** 每次 push，差分语料都把每个程序分别放到 JVM 与 C 后端上跑，
  比对 stdout、stderr 与退出码；自举链必须到达逐字节一致的不动点 B == C。
  （[docs/bootstrap.md](docs/bootstrap.md)）
- **native 上没有 GC，也没有 malloc。** Perceus 引用计数加复用分析推断所有权；编译器前端
  处理 `checker.dawn` 时，峰值 RSS 降了 94%。（[docs/perceus-design.md](docs/perceus-design.md)）
- **trait 与集合都用 Dawn 写。** trait 支持条件 impl 与关联类型；`Map`、`Set`、`List` 是纯
  Dawn 写的 HAMT 与 pvec。Unicode 表、Schubfach 浮点打印、窄浮点与严格 UTF-8 都归语言
  自己，不靠宿主。（[docs/trait.md](docs/trait.md)）
- **刻意没有的东西。** 没有 null、继承、宏、async、自定义运算符和可变引用；可恢复的错误用
  `Result` 和 `?`。（[docs/design.md](docs/design.md)）

## 安装

native 版只支持 Linux x86_64：一个静态可执行文件，内嵌 `std` 与 C 运行时。安装器会先校验
该 tag 的每个文件，再安装。

```bash
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) ;;
  *) printf '%s\n' 'Unsupported platform: native requires Linux x86_64.' >&2; exit 1 ;;
esac
release=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/dawnlang-org/dawn-lang/releases/latest)
tag=${release##*/}  # 也可以写死某个 tag，例如 v0.104.0。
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

装好的 `dawn` 走 C 后端：`run`、`build`、`test` 需要 C 编译器。每次发布还附带
`dawn-pub-api.json` 与 `dawn-pub-api-diff.md`（带效果的公开签名及其变化），以及
`native-bootstrap.json`（这个二进制是怎么构建出来的）。

<details>
<summary>JVM 工具链与从源码构建</summary>

JVM 工具链（JDK 21+）内嵌 `std`，保留 `use java`，有 Java 的地方就能跑：

```bash
release=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/dawnlang-org/dawn-lang/releases/latest)
tag=${release##*/}  # 也可以写死某个 tag，例如 v0.104.0。
base=https://github.com/dawnlang-org/dawn-lang/releases/download/$tag
curl -fsSLO $base/dawn-selfhost.jar
curl -fsSLO $base/dawn-selfhost.jar.sha256
sha256sum -c dawn-selfhost.jar.sha256      # macOS: shasum -a 256 -c

printf 'pub fn main() -> Unit !io = println("hello, dawn")\n' > hello.dawn
java -jar dawn-selfhost.jar run hello.dawn
```

在检出里，`./bin/dawn`（Python 3.11+）用当前源码在 native 链上构建编译器（需要 Linux x86_64
与 C 工具链）；要 JVM 输出或 Java 依赖时设 `DAWN_SEED_CHAIN=jar`（[docs/bootstrap.md](docs/bootstrap.md)）。

</details>

## 工具链

```bash
dawn run myapp          # 编译并运行单个文件或整个项目
dawn test myapp         # 跑内联的 test 块
dawn build myapp -o app # 生成原生可执行文件（JVM 工具链上是 JAR）
dawn fmt myapp          # 原地格式化
dawn doc myapp          # 把公开 API 导出成 JSON
dawn lsp                # 语言服务器，走 stdio
```

项目就是一个含 `src/main.dawn` 的目录；加了依赖才会出现 `dawn.toml`。在检出里用 `./bin/dawn`，
要 JVM 后端就加 `DAWN_SEED_CHAIN=jar`。VS Code 扩展已上架
[marketplace](https://marketplace.visualstudio.com/items?itemName=dawnop.dawn-lang)。

## 文档

- [docs/tutorial.zh-CN.md](docs/tutorial.zh-CN.md)：教程（[英文版](docs/tutorial.md)）
- [docs/spec.md](docs/spec.md)：语言规范
- [docs/history.zh-CN.md](docs/history.zh-CN.md)：按时间排列的每一条工作线
- [docs/README.md](docs/README.md)：设计文档索引；示例在 [examples/](examples/)
- [ROADMAP.md](ROADMAP.md) 与 [CONTRIBUTING.zh-CN.md](CONTRIBUTING.zh-CN.md)：往哪走，以及怎么参与

## 状态

当前工具链 0.107.0。v0.107.0 已发布，源码检出现在默认用 native 链构建
（[发布说明](docs/v0.107.0-release-notes.en.md)）。

## 许可证

[Apache-2.0](LICENSE)；`dawn` fat jar 里的第三方代码列在 [NOTICE](NOTICE)。
