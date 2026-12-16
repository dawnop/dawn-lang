# 分支兄弟类型推断：`if`、staged `if` 与 `match` 的统一分支定型规则

> 状态：**current**（2026-12-16 设计并落地刀 1，对应 issue #1070）。将 `if`、staged `if`、`match`
> 与列表条件元素的分支定型规则收口为一个静态谓词与一条规范条文，不引入推断变量。原有仓库行号指 `a2f4843a9`。

## 1. 问题与根因

没有外层期望类型时，常见写法

```dawn
let expires = if flag { None } else { Some(now + 1) }
let expires2 = if flag { Some(now + 1) } else { None }
```

在 `a2f4843a9` 上两序全部报错：`cannot infer type parameter(s) T for None`。

根因不在语言缺少推断变量，而在 `selfhost/src/check/checker.dawn` 里同一条规则漂成了四份互不一致的实现：

1. 普通 `if`（`check_if`，6203 行）：把外层 `expected` 原样传给两支，从不把已检查分支的确定类型递给另一支，也从不重排。
2. `match`（`check_match`，14403 行）：两轮排臂且向前递结果类型，但直接对 `arm.body` 调 `needs_expected`，不剥块尾（`{ None }` 与嵌套 `if` 失效），也不识别字面量原子（`0` 与 `Float` 失效），且有外层期望时仍重排。
3. staged `if`（`check_staged_if`，10301 行）：有局部谓词 `staged_arm_waits`，剥了块尾并识别字面量原子，但不剥嵌套 `if`/`match`。
4. 列表条件元素（`needs_expected_elem` 的 `LeIf` 臂，4742 行）：用 `if_body_value` 只剥零语句单表达式块，带语句块尾与嵌套均不剥。

结果是同一语言里 `match`、staged `if`、列表条件元素和普通 `if` 对完全相同的分支体给出互相矛盾的接受与拒绝。

## 2. 规范条文

`docs/spec.md` §4.6 新增**分支定型规则**，由普通 `if`、staged `if` 与 `match`（§5 引用）共用：

> **分支定型规则**（`if`、staged `if`、`match` 共用）。没有外层期望时，分支分两轮检查：先按源序检查**自足**的分支，
> 再按源序检查**依赖上下文**的分支。每个分支以外层期望为期望；没有外层期望时，以已检查分支的合并结果为期望，
> 前提是该结果已完全确定且不是 `Never`。一个分支依赖上下文，当且仅当它的值位置（块的尾表达式；嵌套的 `if` 或 `match`
> 取其全部分支，全部依赖上下文才算）是字面量原子，或是单独检查无法确定全部类型参数的形式（`None`、`[]`、零元泛型构造器、
> 泛型函数作值、零参泛型调用、未注解参数的 lambda 等，见 §4.11 同一判据）。分支结果必须同类型。这条规则不引入推断变量：
> 传下去的只有已确定的类型。

实现与条文一一对应：

1. 只在 `expected == None` 时求谓词并重排；有外层期望时保持源序，避免无益地打乱诊断顺序。
2. 期望选择统一为：外层 `Some(e)` 用之；否则已合并结果既非错误/发散（`not is_errorish`）又完全具体（`is_concrete`）时用之；否则 `None`。
3. 合并仍用 `unify_branches` 精确相等，不引入上界、子类型或变型。
4. 类型化抽象语法树（`XIf`、`TArm`）一律按源序拼装，下游不感知检查顺序。

## 3. 统一谓词与下游影响

在 `needs_expected` 旁统一为三个小函数，删除 `staged_arm_waits` 与 `if_body_value`：

- `branch_value(e)`：递归剥掉 `EBlock(_, Some(t), _, _)` 的尾表达式，允许块前有任意语句；无尾的 `Unit` 块原样返回。
- `value_needs_expected(cx, e)`：先 `branch_value`，再对带 `else` 的 `EIf` 与非空 `EMatch` 递归取全部分支合取，其余调 `needs_expected`。供列表 `LeIf` 使用（列表自身的字面量规则留在 §4.11，不混入字面量原子等待）。
- `branch_waits(cx, e)`：结构同上，叶子条件为 `is_lit_atom(v) || needs_expected(cx, v)`。供 `check_if`、`check_staged_if`、`check_match` 共用。

不给 `needs_expected` 本身加 `EBlock`/`EIf`/`EMatch` 臂，避免顺带改动全仓调用实参的两轮检查顺序。

**分析与成本估算（未实测）**：`check_if` 拼出的 `XIf` 仍按源序保存条件、then 与 else，且 `check_expr` 的词法作用域、lambda 捕获边界与效果记录按表达式局部隔离，因此 Core lowering、Perceus RC、JVM codegen、C codegen 与 LSP 均无需改动。谓词只在 `expected == None` 时运行；按树高分析，遇到首个自足分支即停，常见分支为常数步，最坏全等待 `else if` 链为 O(n^2) 次 AST 节点访问（n = 50 约 1250 次常数操作），此为静态结构推算，未单独做微基准实测。

## 4. 外部语言对照

| 语言 | `let e = if f { None } else { Some(1) }` | 机制 | 对 Dawn 的意义 |
|---|---|---|---|
| Swift（SE-0380） | 拒绝：`nil` 需要上下文类型 | 分支刻意独立检查，换全局约束求解性能；允许 `Never` | 反例；Dawn 谓词为静态扫描，不存在求解器爆炸 |
| Rust | 接受 | 推断变量与分支 LUB coercion；发散分支不参与 | 结果相同，但依赖推断变量 |
| OCaml | 接受 | HM 合一与弱类型变量 | 弱类型变量体现局部变量逃逸代价 |
| Gleam | 接受 | HM 合一，各 `case` 子句同类型 | 依赖 HM 合一 |
| Scala | 接受 | `Option[Nothing]` 协变与 LUB | 依赖子类型与变型，与 Dawn §2.5 相悖 |
| Kotlin | 接受 | 约束系统与公共超类型 | 同上 |

理论归属上，Dawn 属于 Pierce 与 Turner 的局部类型推断体系，只向下传递完全已知类型（对应 Odersky、Zenger、Zenger 的 colored local type inference 与 `is_concrete` 闸门，以及 Dunfield 与 Krishnaswami 双向类型综述中的 synth/check 切换）。先检查自足兄弟再把结果作为期望传入，是不引入推断变量时局部类型推断的完整表达。

参考资料：

- Swift SE-0380 `if` and `switch` expressions: https://github.com/apple/swift-evolution/blob/main/proposals/0380-if-switch-expressions.md
- Rust Reference, Type coercions (LUB): https://doc.rust-lang.org/reference/type-coercions.html
- OCaml Manual, Polymorphism and its limitations: https://ocaml.org/manual/polymorphism.html
- Gleam Tour, Case expressions: https://tour.gleam.run/flow-control/case-expressions
- Pierce, Turner, Local Type Inference (TOPLAS 2000)
- Odersky, Zenger, Zenger, Colored Local Type Inference (POPL 2001)
- Dunfield, Krishnaswami, Bidirectional Typing (CSUR 2021)

## 5. 覆盖边界（刀 1 与刀 2）

| 形式 | 刀 1 | 刀 2（未立项） | 说明 |
|---|---|---|---|
| `None`、零元泛型构造器（`Leaf`、`Nil`） | 两序通过 | 通过 | `ctor_needs_expected` 零字段分支 |
| `[]`、全等待元素列表 | 两序通过 | 通过 | `needs_expected` 的 `EListLit` 臂 |
| 泛型函数作值、零参泛型调用（`map.empty()`） | 两序通过 | 通过 | `needs_expected` 既有臂 |
| 未注解参数 lambda | 两序通过 | 通过 | `needs_expected` 既有臂 |
| 字面量原子（`0` 与 `Float`） | 两序通过 | 通过 | `branch_waits` 的 `is_lit_atom` |
| `Ok(x)`、`Err(e)` 等含未出现类型参数的构造器应用 | 仅就绪分支在前时通过 | 两序通过 | 需扩展 `needs_expected` 的 `EApply` 臂，涉及调用点两轮顺序，留刀 2 单独评估 |
| 全歧义（`None`/`None`、`Ok`/`Err`、`[]`/`[]`） | 保持原诊断与提示 | 保持原诊断与提示 | 均等待时无可借类型，按源序逐个以 `None` 期望检查 |
| 一侧发散（`panic`/`return`） | 保持原诊断 | 保持原诊断 | `Never` 不提供期望类型（与 `let` 绑定组合时照旧追加 `cannot bind Never`） |

实测说明：因就绪分支的确定结果会作为期望传入后续分支（与既有 `match` 一致），`if c { Some(2) } else { Some(1.5) }` 在实测中报 `field value of Some is Int, got Float`（与 `match` 同形一致），而两支均为已有变量（如 `a: Option[Int]` 对 `b: Option[Float]`）仍报 `the if branches have mismatched types: Option[Int] vs Option[Float]`。

## 6. 不做的（理由）

1. **推断变量与全局/局部合一**：违反 `docs/spec.md` 无推断变量原则，牵连全部 `Ty` 消费者且会降低错误定位清晰度。
2. **先查全部再回滚重查**：`check_expr` 带 `!io`（含 comptime 求值），重查会重复副作用，且嵌套深度 d 时最坏指数级重查。
3. **公共上界、子类型与 `Option[Nothing]`**：`docs/spec.md` §2.5 明确排除子类型与变型。
4. **分支间对称求合（如 `Some(2)` 与 `Some(1.5)` 两序都过）**：需要上界或推断变量，与 `match`、列表和 §4.3 首个自足者定型的语义不符。
5. **在刀 1 中给 `needs_expected` 加 `EBlock`/`EIf`/`EMatch` 臂**：会改变全仓调用实参的两轮顺序，留给刀 2 单独评估与验证。
6. **全歧义时合并诊断或改写报错文案**：保持既有报错与提示逐字不变，避免噪音性破坏。
7. **全局按源码位置重排诊断**：改动面波及全仓全部诊断输出，属于独立议题。
8. **有外层期望时依然重排分支**：对类型检查没有任何收益，只会打乱诊断顺序。
9. **直接照搬 Swift SE-0380 的分支独立结论**：Swift 的约束源于全局约束求解成本，不适用于 Dawn 的静态单次扫描谓词。
