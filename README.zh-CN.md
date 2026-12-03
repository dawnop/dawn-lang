<!-- doc-check: translation-of README.md @ e28f7f4f3860f8ea -->

<p align="center">
  <a href="https://dawn-lang.dawnop.com">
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
  <a href="https://github.com/dawnop/dawn-lang/actions/workflows/ci.yml"><img
    src="https://img.shields.io/github/actions/workflow/status/dawnop/dawn-lang/ci.yml?branch=main&amp;label=CI"
    alt="CI"></a>
  <a href="https://github.com/dawnop/dawn-lang/releases"><img
    src="https://img.shields.io/github/v/release/dawnop/dawn-lang" alt="Latest release"></a>
  <a href="LICENSE"><img
    src="https://img.shields.io/github/license/dawnop/dawn-lang" alt="License"></a>
  <a href="https://dawn-lang.dawnop.com"><img
    src="https://img.shields.io/badge/website-dawn--lang.dawnop.com-4F46E5" alt="Website"></a>
  <a href="https://dawn-lang.dawnop.com/playground.html"><img
    src="https://img.shields.io/badge/playground-try%20it-7C3AED" alt="Playground"></a>
  <a href="https://marketplace.visualstudio.com/items?itemName=dawnop.dawn-lang"><img
    src="https://img.shields.io/badge/VS%20Code-marketplace-007ACC"
    alt="VS Code extension"></a>
  <img src="https://img.shields.io/badge/backends-JVM%20%7C%20C%20%7C%20cuTile-DB2777"
    alt="Backends: JVM, C and cuTile">
</p>

*[English](README.md) — 正本是英文；本文是它的译本，`scripts/doc-check.py` 盯着两者不脱节。*

一门**小而优雅的函数式语言**：不可变数据、代数数据类型与穷尽的模式匹配、把效果写进
类型签名。语言小，实现也小——紧凑的标准库保持**零 `use java`**；编译器**已自举且只此一套**
（最初的 Kotlin 实现归档在 `kotlin-final` tag）。两个**平级**后端：**JVM 字节码**与 **C**
（再交给 `cc`）；同一份源码在两边给出同一个答案，这件事由门禁机器管着，不是一句承诺。
NVIDIA GPU 另有一个 **cuTile 设备后端**：kernel 体是一个带具名效果的普通 Dawn 函数，
降低成 CUDA Tile IR 之后经 CUDA driver 启动；同一段宿主程序在没有 GPU 的机器上由纯的
假设备跑完，给出同一个答案。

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

## 安装

release 提供 native 编译器和显式 JVM 工具链。所有文件从同一个 tag 下载，使用前核对 SHA-256。

**Native**（仅 Linux x86_64）：一个静态可执行文件，内嵌 `std` 与 C 运行时。
安装需要 Python 3.10+ 和 curl。下载的文件本体安装为 `~/.local/bin/dawn`，版本行仍保留
`dawnc <version> (native)`。其他 native 平台明确不支持，并在下载前失败。

```bash
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) ;;
  *) printf '%s\n' 'Unsupported platform: native requires Linux x86_64.' >&2; exit 1 ;;
esac
release=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/dawnop/dawn-lang/releases/latest)
tag=${release##*/}  # Or set a fixed tag, such as v0.104.0.
base=https://github.com/dawnop/dawn-lang/releases/download/$tag
curl -fsSLO $base/dawnc-linux-x86_64
curl -fsSLO $base/dawnc-linux-x86_64.sha256
curl -fsSLO $base/dawn-toolchain.json
curl -fsSLO $base/install-native.py
python3 install-native.py --tag "$tag" --from-dir . --prefix "$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"

printf 'pub fn main() -> Unit !io = println("hello, dawn")\n' > hello.dawn
dawn run hello.dawn
```

`dawn-toolchain.json`（schema 2）把 tag、完整源码提交、Linux x86_64 目标、native checksum、
大小和 build id 绑定到产出它的 native builder、它所自举的种子，以及 JVM 参照 JAR。
安装器校验元数据、checksum、ELF 架构和 native 身份，再原子替换 `bin/dawn`；失败时保留原入口。旧 `dawn` 若为符号链接，只替换链接本身，不覆盖目标。
在线安装可运行 `python3 install-native.py --tag "$tag"`，省略 `--tag` 时只解析一次 latest。
用 `--prefix /your/prefix` 选择其他位置。不创建 `dawnc` 别名，运行时不选择后端。

**JVM**（JDK 21 及以上）：用 `java -jar` 显式选择。JAR 内嵌 `std`，没有 native release
的平台仍可使用这条路径。

```bash
release=$(curl -fsSL -o /dev/null -w '%{url_effective}' https://github.com/dawnop/dawn-lang/releases/latest)
tag=${release##*/}  # Or set a fixed tag, such as v0.104.0.
base=https://github.com/dawnop/dawn-lang/releases/download/$tag
curl -fsSLO $base/dawn-selfhost.jar
curl -fsSLO $base/dawn-selfhost.jar.sha256
sha256sum -c dawn-selfhost.jar.sha256      # macOS: shasum -a 256 -c

printf 'pub fn main() -> Unit !io = println("hello, dawn")\n' > hello.dawn
java -jar dawn-selfhost.jar run hello.dawn
```

安装后的 `dawn` 运行 C 后端，拒绝 `use java`。Java 工程显式选择 JVM 工具链。
native 的 `run`、`build` 与 `test` 需要 C 编译器，WebAssembly 输出需要 clang 与 WASI，
包下载需要 curl。能力边界见[工具链](#工具链)。

release 还提供 `dawn-pub-api.json`，列出 `std` 与 `packages/` 的全部公开签名及效果行；
`dawn-pub-api-diff.md` 给出与前一 release 的分类差异。升级前读后者：效果写在类型中，
这份报告会点明这些签名中的效果扩张。

release 还提供 `native-bootstrap.json`，记录构建该二进制的 native 链。安装器不下载它，
`dawn-toolchain.json` 引用它的摘要。已发布的 release 资产永不被替换：错版发新 tag。

**从仓库检出**（本文其余部分默认的路径）：`./bin/dawn` 使用种子 lock 的默认链，现为 `native`，
从当前源码构建并缓存 S → A → B，再执行 B。
JVM 产物、Java 依赖、`lock` 或需要 Java 类型解析的 LSP 会话显式设 `DAWN_SEED_CHAIN=jar`。
`DAWN_SEED_CHAIN=native` 可显式选择默认的 native 链。
源码启动器需要 Python 3.11+；native 链还需要 Linux x86_64 与 C 工具链。两链不自动回退。
JAR 种子按 `scripts/seed-checksums.txt` 校验；native 种子及配对 std/runtime 按种子 lock 校验。

### 一个项目

一个项目就是一个装着 `src/main.dawn` 的目录。没有别的东西要创建，所以也没有 `dawn new`：

```text
myapp/
├── dawn.toml     # 有依赖之后才需要
└── src/
    └── main.dawn # pub fn main() -> Unit !io
```

`dawn run myapp` 编译并运行它；`src/` 下放多少个模块都行，`examples/projects/hello_mod`
就是这个形状、里面放了三个。`dawn.toml` 起手是两行 `schema = 1` 与 `name = "myapp"`，
之后交给 `dawn add <spec> --dir myapp` 维护。

## 特别在哪儿

每条后面括号里是**能去核对的东西**：一条门禁、一份实测、一节规范。

### 一、效果进类型

函数默认纯，碰 IO 必须标 `!io`，看签名即知它碰不碰外界；签名不说而函数伸手到外界，是编译
错误。（`scripts/doc-check.py` 的 effect-inference 探针把两个分支都钉住了：显式声明为纯却
调用 `println` 的签名被拒，不写效果的那个推断出 `!io`。）

第二条轴是**用户自己声明的具名效果**：`effect` 声明操作，`with handle` 就地应答，标签随签名
传播，只在 handle 这一个语法节点上被减掉。

```dawn run
effect Ask {
  fn ask() -> Int
}

## 纯函数。签名上写着它要问，但没说去哪儿问。
fn total() -> Int !Ask = ask() + ask()

pub fn main() -> Unit !io = {
  with handle Ask { ask() => 21 }
  println("${total()}")
}
```

臂有两种形状。**尾恢复**臂就是普通闭包：就地运行，返回值即操作的结果，不捕获延续。声明为
`ctl` 的效果还可以带**控制臂**（`op(x) resume k => ...`）：它绑定延续而不是恢复延续，`k` 是
一个普通函数值，可以活得比装 handler 的那一帧更久，最多再被恢复一次。确定不会再恢复的延续，
对它调 `discard` 丢弃。

两种形状都有规范、两个后端都实现了、对拍语料也盯着，而且**这一档的内部使用者就在本仓**：
`std/io` 声明了 `Fs`、`Proc`、`Env`、`Exit` 与 `Console`，`std/gpu` 声明了 `Gpu`，`std/mem`
声明了 `Mem`，每条声明旁边就是生产装的 handler，除 `Mem` 外测试里另有假实现。`doc-check.py` 持有这份清单
（`NAMED_EFFECT_EXPECTED`），`std/` 或 `selfhost/src/` 下别处冒出声明，它就把这一段判红。
编译器自己也跑在这一档上：它的 `main` 被 `Fs` 与 `Exit` 的 handler 包着，driver 的分析测试
则把同一份代码跑在一棵内存里的文件树上（`selfhost/src/driver/fsmem.dawn`）。
（[docs/spec.md](docs/spec.md) §6.5；[docs/oneshot-design.md](docs/oneshot-design.md)；
对拍语料 `scripts/spike-native/effect_handler.dawn`；示例集 `examples/effects/`。）

### 二、两个后端，一个答案，机器保证

多后端语言普遍带着一份「已知分歧」清单。这里没有，因为分歧会红灯：

- `scripts/spike-native/run.sh`——整套差分语料两边编、两边跑，比 **stdout、stderr、
  退出码**，外加一档 AddressSanitizer。
- `scripts/intrinsic-parity.py`——走原语表，任何 primitive 只在一个后端有实现就红。
- `scripts/native-cli-diff.sh`——把 native 二进制的 `fmt`/`doc`/`add`/`lsp` 输出按**字节**
  钉在 JVM 工具链的输出上。
- 以上每次 push 都跑，另有 `unicode`/`array`/`hamt`/`pvec`/`path`/`inflate`/`error`/`rc`/`narrow`
  九份契约同行。太贵而不进每次 push 的是 `scripts/native-fixpoint.sh`——**整个编译器**：
  JVM 发的 C == native 自己发的 C == 再发一次的 C。

规范把它写成了承诺（[docs/spec.md](docs/spec.md) §12.1）。它的**适用范围**是两个后端都能编的
那些程序：C 后端拒绝 `use java`，所以带 Java 互操作的程序只有一个答案、不在对拍之内。
`scripts/spike-native/` 下的每个语料入口按构造都在这个交集里，只有少数标了 `.jvm-only` 的除外：
它们的主题就是 Java 边界本身，对拍脚本改为检查 C 后端会拒绝它们（[工具链](#工具链)）。

同一条思路一直伸到 GPU 上。**cuTile 设备后端**上的 kernel 要在真硬件上与手写的宿主参考实现
对拍，`scripts/tile-gpu-diff` 跑这件事并把判词追加进台账；台账末行盖不住的 tile 路径改动，
CI 的台账门会判红。宿主侧仍然跑在 JVM 或 native C 上：只有 native 那侧碰 `libcuda`，
JVM 上真设备的 launch 一律被拒。
（[docs/tile-backend-design.md](docs/tile-backend-design.md)。）

### 三、native 侧既没有 GC，也没有 malloc/free

所有权由编译器推导，走 Perceus 引用计数 + 复用分析（`rc == 1` 就地改写），用户代码里没有
任何内存管理原语。整个编译器前端跑 `checker.dawn` 的实测：**峰值 RSS 降了 94%**。
（[docs/perceus-design.md](docs/perceus-design.md) §5.7、§6.4；门禁 `scripts/rc-contract`、
`scripts/array-contract`、`scripts/map-reuse-contract` 与 spike-native 常开的 `detect_leaks=1`。）

### 四、语义不借宿主

答案不该随宿主的版本变，所以有数据的地方语言自己带数据：

- **Unicode 大小写表与分类表是编译器的**（`selfhost/src/embed/unicode_case.dawn`、`unicode_class.dawn`）：
  codegen 写进 `dawn/rt/Strings`、`__emitc` 写进生成的 C，两边领同一份表。
  （`scripts/unicode-contract`，每次 push。）
- **`Float` 渲染是纯 Dawn 的 Schubfach**（`std/fmt.dawn`），规则由规范拥有，不随宿主的算法。
- **窄浮点格式是自己的算术，不是向宿主的一次转换**（`std/narrow.dawn`）：bfloat16、
  binary16、binary32 是 `Float` 之上的 opaque 类型，每个运算都按该格式正确舍入，并在两个
  后端上对着精确有理数 oracle 核对。（`scripts/narrow-contract`，每次 push。）
- **UTF-8 解码器是自己的严格 walker**（`runtime/c/dawn_rt.c`）：拒 overlong 形式、代理半区、
  超出 U+10FFFF，畸形输入答 U+FFFD。
- `Ord[String]` 是**码点序**，`cmp` 只承诺 `-1`/`0`/`1`（[docs/spec.md](docs/spec.md) §3.5）。

### 五、trait 有条件 impl 和关联类型，集合是 Dawn 写的

单参数、名义式的 typeclass，字典传递。条件 impl（`impl[T: Eq] Eq[List[T]]`）与关联类型
（`type Item`，`C.Item` 投影随实例化归约）都在；不少预置 trait 背着语法：
`Eq`→`==`、`Ord`→`<`、`Show`→`${...}`、`Iter`→`for..in`、`Index`→`[]`，
以及 `Add`/`Sub`/`Mul`/`Div`/`Rem`/`Neg`→`+ - * / %` 与一元 `-`，用户类型写个 impl 就能用。
（完整清单以 `dawn doc --stdlib` 的输出为准，这里不再数。）
没有单态化——**具体类型的调用点不走字典，直接静态调用**，字典只在泛型边界出现。

`Map`/`Set` 是 32 路 HAMT、持久 `List` 是 pvec，都在 `std/` 里用纯 Dawn 写。后端要实现的
集合原语只有少数几个 `Array` 操作加一个 `popcount`——所以新后端把全部容器白拿。
（[docs/spec.md](docs/spec.md) §3.5、§4.8；[docs/trait.md](docs/trait.md)；
门禁 `hamt-contract`/`pvec-contract`/`array-contract`。）

### 六、自举，而且种子纪律是机器强制的

链条是 种子 → A → B → C，`cmp B C` 必须逐字节相等；tag 上 `release.yml` 重跑整条链，任一环红
则 release 不出。`selfhost/src` 只准用**当前种子已支持**的语言特性——种子编不动 HEAD 直接红。
日常的 oracle 是 `scripts/selfhost-prev-diff.sh`：上一 release 与 HEAD 编同一语料，**未声明的
字节差异红灯**。（[docs/bootstrap.md](docs/bootstrap.md)。）

## 同样重要的是没有什么

没有 null、没有继承、没有宏（要编译期计算就写 `comptime { ... }`，结果烧进常量池）、
没有 async、没有**用户自定义**运算符（运算符集固定，其中比较、下标、迭代与算术运算符经上面那些 trait 分派到你的
类型）、没有可变引用。理由见 [docs/design.md](docs/design.md)。

**「没有异常」要说准**：Dawn 没有 `throw`/`catch`，可恢复失败一律走 `Result` + `?`。
`use java` 调用抛出的异常仍会**穿透** Dawn 栈并终止程序（等同 panic 语义）。边界上有两个
屏障，都返回 `Result[T, ForeignError]`：`catch_fault` 拦外部失败、放 panic 穿透，
`catch_panic` 是隔离点；`bracket` 谁也不拦，只保证 release 在每条退出路径上恰好跑一次。
（[docs/spec.md](docs/spec.md) §9.8。）

## 工具链

显式选择入口：

| 入口 | 编译器宿主与默认构建产物 |
|---|---|
| 安装后的 `dawn` | Native C 后端；`dawn build app -o app` 写出本机可执行文件。仅 Linux x86_64。 |
| 检出中的 `./bin/dawn` | 默认使用 native 源码链，在 Linux x86_64 配合 C 工具链构建并执行当前 B；`./bin/dawn build app -o app` 写出本机可执行文件。`DAWN_SEED_CHAIN=jar ./bin/dawn build app -o app.jar` 写出可执行 JAR，需要 JDK 21+。两条源码链均需要 Python 3.11+。 |
| `java -jar /absolute/versioned/dawn-selfhost.jar` | 显式运行该 release 的 JVM 工具链，默认产物同上。需要 JDK 21 及以上。 |

安装后的命令不会在失败后切换到 Java。把检出的 `bin` 放到 PATH 最前面，就会选中该检出的源码启动器及其选定的链。编辑器要选择特定编译器时，请使用绝对路径。

`<target>` 可以是单个 `.dawn` 文件，也可以是项目目录（`src/main.dawn` 为入口）。

```bash
# 需要 Linux x86_64、Python 3.11+ 与 C 工具链。首次运行下载锁定的 native 种子和配对库，再构建当前 stage B。
./bin/dawn run examples/projects/hello_mod        # 编译并运行（单文件或多模块项目）
./bin/dawn test <target>                    # 跑源码里内联的 test 块（构建时剥除）
DAWN_SEED_CHAIN=jar ./bin/dawn build <target> -o app.jar        # JVM 后端：可执行 jar
DAWN_SEED_CHAIN=jar ./bin/dawn build <target> --native -o app   # 把上一步那个 jar 交给 GraalVM native-image 打包
                                            #   （不是 C 后端；见下）
./bin/dawn fmt <target>                     # 就地格式化（--check 供 CI 校验）
./bin/dawn doc <target>                     # pub API 导出为 JSON；add 保格式编辑 dawn.toml
./bin/dawn lsp                              # LSP 服务器（stdio，编辑器用）
```

依赖有两种：源码包（`url` + `hash` 内容寻址，MVS 选单一版本，impl 一致性需要它）与
`[java-deps]`（coursier 解析 Maven 传递依赖，只在 JVM 后端有意义），
见 [docs/package-design.md](docs/package-design.md)。

内置 LSP 服务器两个后端各有一份、输出逐字节对齐：实时诊断、悬停、跳转定义、文档大纲；
前端做了完整的错误恢复，文件残缺时一次报出全部错误。VS Code 扩展已上
[marketplace](https://marketplace.visualstudio.com/items?itemName=dawnop.dawn-lang)
（`dawnop.dawn-lang`）。默认启动 `dawn lsp`，使用 PATH 上安装的 native 命令。
使用仓库检出时，把 `dawn.lspPath` 设为其中 `bin/dawn` 的绝对路径。显式使用 JVM 服务时，
把 `dawn.lspPath` 设为 `java`，把 `dawn.lspArgs` 设为
`["-jar", "/absolute/versioned/dawn-selfhost.jar"]`。扩展在末尾追加 `lsp`，不经 shell 逐参数传递；
任一配置变化都会重启服务。Neovim / Helix 配置见 [editors/](editors/)。

JVM 构建可用 `DAWN_SEED_CHAIN=jar ./bin/dawn build app --native -o app` 或
`java -jar /absolute/versioned/dawn-selfhost.jar build app --native -o app`，把 JAR 交给
GraalVM `native-image` 打包，`use java` 仍可用。安装后的 `dawn` 经 C 构建，内嵌 `std` 与运行时，
拒绝 `use java`；native 已是默认产物，因此它也拒绝 `--native`。JAR 种子仍由 `scripts/seed-release.txt` 选择，native 源码自举有独立的已资格种子 lock。源码默认链现为 native；显式 JVM 后端仍是一等目标。
其余细节见 [docs/native-driver-plan.md](docs/native-driver-plan.md)。

## 文档

站点渲染的每一篇都有中英两版：本 README（[README.md](README.md) 是正本，本文是译本）、
站点首页、教程、标准库参考、规范、历史与早期设计决定。规范与早期设计决定是其中唯一以中文
为正本的一对——每次改语言都在中文里改它们，所以正文写在那边，英文按它登记。`docs/` 其余部分是设计方案、
计划与落地日志，**仍然是中文的**，这是有意为之、且暂时不变：它的读者是作者本人，一段要先
翻译才能写出来的话，就是一段写不出来的话。

- [docs/tutorial.md](docs/tutorial.md) — 上手教程（另有[中文版](docs/tutorial.zh-CN.md)）
- [docs/history.md](docs/history.md) — 历史：从第一个提交到今天的时间线，一条工作线一条，
  末尾列出后来被推翻的决定（另有[中文版](docs/history.zh-CN.md)）
- [docs/design.en.md](docs/design.en.md) — 早期设计决定（M0–M7）：设计目标与决策记录，
  当时为什么是这样而不是那样（正本是 [docs/design.md](docs/design.md)）
- [docs/spec.en.md](docs/spec.en.md) — 语言规范（权威定义；正本是 [docs/spec.md](docs/spec.md)）
- [docs/bootstrap.md](docs/bootstrap.md) — 自举链与种子推进协议（中文）
- [docs/README.md](docs/README.md) — 全部设计文档的索引，每份都标了状态；示例在 [examples/](examples/)

## 状态

当前工具链 0.107.0，M0–M8 已实现。此后的主线（C 后端与 native 自举、Perceus、trait v2、
效果处理器、包管理，以及 [cuTile 设备后端](docs/tile-backend-design.md)）落地记录在
`docs/` 各自的设计文档里，[docs/history.md](docs/history.md) 按时间把它们一条一条列出来。

[v0.107.0 英文发行说明](docs/v0.107.0-release-notes.en.md)说明迁移
（[中文状态与说明](docs/v0.107.0-release-notes.md)）。源码检出默认已切到 native；
正式发布仍须完成切默认后的规定观测期。

## 路线图与贡献

[ROADMAP.md](ROADMAP.md)（英文）写明工作朝哪去、哪些线已关账；具体可上手的
起点放在 GitHub issues 里。[CONTRIBUTING.zh-CN.md](CONTRIBUTING.zh-CN.md)
讲清一个改动在这里从想法走到代码的路：先写设计文档，用门禁代替审查清单。

## 许可证

[Apache-2.0](LICENSE)。`dawn` fat jar 打包的第三方代码及其各自的许可证见 [NOTICE](NOTICE)。
