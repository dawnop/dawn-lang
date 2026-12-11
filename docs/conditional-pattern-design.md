# 条件模式绑定设计

> 状态：**proposed**。动码前的调研与方案，尚未评审通过；`let-else`、`if-let`、
> `while-let` 均未实现。本文不修改语言规范，也不构成实施排期或已交付声明。

## 一、问题与现状证据

目标是把「取出成功值，否则离开」和「匹配后执行」写在控制流入口，而不隐藏失败路径。
例如现有 `builtin_sig` 先用 `match` 解开 `Option`，`None` 臂直接返回，成功值再用于后续
可见性判断（[selfhost/src/check/checker.dawn:2602][c-example]）。这已经能表达需求；
本提案只减少这类嵌套，不声称带来性能收益。

下表固定到基点 `81ebc86d7`，是全文关于**当前语言**的依据；后文「拟」均为新增合同。

| 依据 | 当前规范与 selfhost 实现 |
|---|---|
| B1 绑定 | `let` 不可变，同一 scope 重名报错，嵌套 scope 可遮蔽；初始化先于声明。[docs/spec.md:1122][s-bind]；[selfhost/src/check/checker.dawn:522][c-declare]、[selfhost/src/check/checker.dawn:9323][c-let]。 |
| B2 pattern | 构造器、记录、tuple、list、递归 or-pattern 共用匹配语义；alternative 名字和类型一致，第一支是 canonical binding；普通结构性 `let` 要不可反驳，复杂度预算耗尽即拒绝。[docs/spec.md:1833][s-pattern]；[selfhost/src/check/checker.dawn:3549][c-or]、[selfhost/src/check/checker.dawn:9391][c-letpat]。 |
| B3 分支 | `if` 可作值，无 `else` 时是 Unit 语句；`match` 必须穷尽。checker 在各 match 臂独立推入 scope，并合一结果类型。[docs/spec.md:1458][s-if]、[docs/spec.md:1872][s-exhaust]；[selfhost/src/check/checker.dawn:6203][c-if]、[selfhost/src/check/checker.dawn:14403][c-match]。 |
| B4 循环与跳转 | `while` 为 Unit，条件为宿主 Bool；`break`/`continue` 是 Never，指向最内层源码循环且不跨函数边界。[docs/spec.md:1486][s-loop]；[selfhost/src/check/checker.dawn:9508][c-while]、[selfhost/src/check/checker.dawn:2854][c-jump]、[selfhost/src/check/checker.dawn:6136][c-jumpty]。 |
| B5 bottom | Never 只能直接写在返回位，返回 Never 的体必须发散；`io.exit` 仍为 Unit。块检查主要采用尾表达式类型，不能假定已有通用可达性证明。[docs/spec.md:355][s-never]；[selfhost/src/check/cx.dawn:2219][c-typeuse]、[selfhost/src/check/checker.dawn:16150][c-fnbody]、[selfhost/src/check/checker.dawn:9251][c-block]、[selfhost/src/check/types.dawn:4743][c-panic]、[selfhost/src/check/types.dawn:5094][c-exit]。 |
| B6 效果 | 函数体计入所有调用效果的并；io 不覆盖具名效果，行的并也不能吞掉效果变量。[docs/spec.md:1893][s-eff]、[docs/spec.md:1934][s-effrule]；[selfhost/src/check/checker.dawn:582][c-eff]、[selfhost/src/check/checker.dawn:9242][c-applyeff]、[selfhost/src/check/types.dawn:648][c-effunion]。 |
| B7 捕获 | 闭包按值捕获普通绑定，拒绝捕获普通 `var`；证据不作为普通闭包捕获。V/C/W 与域出口有不同义务，K3b-2 已传播实际依赖，K4 的域消解及控制边界仍未完成。[docs/spec.md:1450][s-closure]、[docs/spec.md:1969][s-capture]；[selfhost/src/check/checker.dawn:7507][c-capture]、[selfhost/src/check/value_capture.dawn:87][c-values]。 |
| B8 语法边界 | 当前 AST 只有普通 let、结构性 let、表达式条件 if 和 while；parser 没有本提案分支。结构性 let 不收类型标注；if/while 头关闭尾块。[docs/spec.md:1185][s-header]；[selfhost/src/front/ast.dawn:466][a-stmt]、[selfhost/src/front/parser.dawn:2648][p-let]、[selfhost/src/front/parser.dawn:2706][p-while]、[selfhost/src/front/parser.dawn:3836][p-if]。 |

## 二、语言比较与选择

外部资料查阅于 2026-12-11；以下比较是选择理由，不是 Dawn 的现行规则。

| 语言 | 相关设计与启示 |
|---|---|
| Rust | `let P = e else { ... };` 允许可反驳模式，else 必须是 never，成功绑定进入后续 scope；有 initializer 边界限制。采用显式失败分支这一点。[Rust Reference](https://doc.rust-lang.org/stable/reference/statements.html#let-statements) |
| Rust 条件链 | 2024 edition 的 if/while 可用顶层 `&&` 连接 let 与 Bool 条件，不能任意嵌入 `\|\|`；它还依赖 if-let 的 rescoping。链会增加部分成功时的作用域和失败合流合同，首版不引入。[Edition Guide](https://doc.rust-lang.org/stable/edition-guide/rust-2024/let-chains.html) |
| Swift | `if let` 的 Optional 绑定只在成功体可见，`guard let` 的绑定供后续代码使用；guard 的 else 必须退出该 scope 或调用 Never 函数。逗号可连接绑定与 Bool 条件。采用两种 scope 的区分，但不新增 `guard` 关键字或 Optional 专用的省略构造器形式。[The Basics](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/thebasics/#Optional-Binding)、[Control Flow](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/controlflow/#Early-Exit) |
| Kotlin | `val x = e ?: return ...` 的 Elvis 右侧仅在空值时执行；smart cast 可利用类型检查及退出路径收窄原值。这里选择显式 pattern 新绑定，不增加按控制流改变旧绑定类型的规则。[Null safety](https://kotlinlang.org/docs/null-safety.html#elvis-operator)、[Type checks and casts](https://kotlinlang.org/docs/typecasts.html#smart-casts) |
| Gleam | `let assert` 在部分模式失败时 crash，可附消息；`use` 则把余下代码变成匿名回调。前者不适合表示可恢复的失败，后者引入函数边界；本提案两者都不采用。[Let assert](https://tour.gleam.run/advanced-features/let-assert/)、[Use](https://tour.gleam.run/advanced-features/use/) |
| OCaml | 普通局部 `let P = e in body` 匹配失败会抛 `Match_failure`；`let*` 等 binding operator 展开为库函数与回调。保留 match 作为语义参照，不增加隐式失败或可重载绑定运算符。[Expressions](https://ocaml.org/manual/5.3/expr.html)、[Binding operators](https://ocaml.org/manual/5.4/bindingops.html) |

**建议采用 `let P = e else { D }`、`if let P = e { T } else { F }`、
`while let P = e { B }`。** 选择尺度是语言纯度与架构一致性：三者共享一个 pattern
文法，失败控制显式，只有既有 match/while 的运行语义，不引入 callback、隐式异常、
可重载控制流或对 Option/Result 的特权。这里只作推荐，仍须评审。

## 三、拟议语法与作用域

以下为拟议文法，P 不含 match 臂外层的 `if guard`；其内部递归、限定构造器和 `|`
沿用 B2。只提供不可变 let，不开放 `var` 变体或 pattern 类型标注，类型由 e 推断。
需要标注时先用普通 let 给来源定型；这延续 B8 的结构性 let 边界。

```text
let_else  := "let" P "=" e "else" block
if_let    := "if" "let" P "=" header_expr block ["else" (block | if_expr)]
while_let := "while" "let" P "=" header_expr block
```

不把 `let P = e` 开放成 Bool 表达式。`&& let`、`|| let`、逗号条件列表和头部 guard
均拒绝，需嵌套 if-let 或写 match。header_expr 拟沿用 B8 的禁尾块上下文，记录 pattern
的花括号由 pattern parser 消费。let-else 的 e 若以未被外层括号包住的 `}` 结束，拟要求
括号，如 `let P = (match source { ... }) else { D }`，避免与 initializer 自己的 else
争抢。此限制只用于带 else 的新形式，不改变普通 let。else 拟允许紧随 initializer 的
下一行，不能跨另一条语句；内层 if 必须先消费自己的 else，缺少外层 else 不得猜配。

| 位置 | let-else 新绑定 | if-let 新绑定 | while-let 新绑定 |
|---|---|---|---|
| e 与 pattern 声明位 | 不可见；声明位是 fresh name | 同左 | 同左 |
| 成功体 | 从语句结束到原 block 末尾 | 仅 T 及其嵌套 block | 仅本轮 B 及其嵌套 block |
| D / F / else-if | 不可见，按外层 scope 查找 | 不可见，else-if 自建 scope | 无循环 else |
| 整个构造之后 | 在原 block 内可见 | 不可见 | 不可见 |

同名外层绑定仍可在 e 和失败分支被引用；成功路径上新名字按上述边界遮蔽它。
let-else 在**原 scope** 的重复声明仍报错，不能因展开而获得隐式嵌套 scope（B1）。
每轮 while-let 建立新的不可变 binding，闭包捕获的是那一轮的值。
or-pattern 只向成功环境提交第一支的 canonical symbols，重复名字与不一致绑定复用 B2。
不可反驳 P 在三种形式均接受，不增加 warning；即使失败不可达，也检查显式 else 的
类型、效果及合法性，避免编译结果随 usefulness 优化改变。

<!-- doc-check: skip-check Proposed conditional-pattern syntax is not implemented. -->
```dawn skip-check
fn value_or_zero(value: Option[Int]) -> Int = {
  let Some(x) = value else { return 0 }
  x
}
```

<!-- doc-check: skip-check Proposed if-let and while-let fragments require unimplemented syntax and surrounding declarations. -->
```dawn skip-check
let answer = if let Some(x) = value { x } else { 0 }
while let Some(item) = next_item() {
  consume(item)
}
```

## 四、else 的不落返要求与类型

let-else 的 D 拟在原函数返回上下文、原循环上下文中检查，不能使用 P 的新绑定。
**只有检查结果为 `TyNever` 才接受**；这表示 D 不会正常继续到需要新绑定的后续代码，
不要求它一定终止进程。已有 `return`、合法的 `break`/`continue`、`panic` 和静态返回
Never 的调用均可作为尾表达式（B4/B5）；返回值须符合原函数签名，跳转仍受函数边界约束。
`TyError` 只抑制派生诊断，不能当成证明。下面均是拟议验收，不是当前可用语法。

| D 的形状 | 拟议结果与理由 |
|---|---|
| `{ return fallback }`、循环体中的 `{ continue }` / `{ break }` | 接受，目标分别是原函数或原源码循环。 |
| `{ log_failure()` 换行 `panic("missing") }` | 接受；log 的效果不能消失。 |
| `{ if c { return a } else { return b } }` | 接受，两臂合流仍是 Never。 |
| `{ () }`、`{ log_failure() }` 且调用回 Unit | 拒绝，会正常落入没有绑定的后续路径。 |
| `{ () => panic("missing") }` | 拒绝，只创建函数值，没有执行发散调用。 |
| `{ io.exit(1) }`、`{ while true { ... } }` | 拒绝；按 B4/B5 的静态 Unit 契约，不从函数名或循环常量猜测发散。 |
| `{ return a` 换行 `0 }` | 首版保守拒绝；B5 的块尾类型不是 Never，不新增 CFG 证明。 |
| `{ ordinary_option()? }` | 不能仅因有 `?` 接受：成功时仍有值，可继续执行；D 整体必须为 Never。 |

if-let 有 else 时拟像两臂 match 一样接受外层期望并合一结果；Never 臂不要求有值。
无 else 时仅作语句，补 Unit 失败臂，成功体须可用于 Unit。while-let 为 Unit 语句，体同普通 while。
来源 e 拟先独立定型，不从 P 或成功体反向解决无类型的 `[]`、`None`；错误提示先标注
来源，不借本批修正分支推断。若来源本身推断为 Never，首版沿用 B5 对无值绑定的保守
拒绝，不伪造 pattern 的字段类型；普通 let 的推断行为也不改变。

## 五、效果、捕获与展开

拟议静态效果：let-else 取 e、D 及后续代码的调用效果之并；if-let 取 e、T、F 的并；
while-let 取 e、B 的并。运行时只执行所选分支；静态检查不因失败少见、分支发散或
pattern 不可反驳而删掉效果。具名标签、效果变量和关联投影均按 B6 原样传播。
语法本身不新增效果，不安装 handler，也不在创建闭包时提前应答闭包的调用效果。

捕获拟区分普通 symbol 捕获和值的依赖契约：V 是可达值依赖，C 是闭包捕获合同，
W 是见证的完整 support（B7）。成功绑定的类型、实际来源依赖、函数 C、
trait witness W 及自由 Scope 均不能在解构后丢失；合流沿用 B7，不能把 Unit 返回当作
域逃逸豁免。实现时须显式对接 pattern 各投影的依赖记录，不能只调用 `check_pattern`
就宣称已完成传播；普通 let 的 `value_capture.bind` 是独立步骤（B1/B7）。
纯的调用效果不意味着捕获为空；无捕获的函数也不能丢掉其调用效果。
新绑定可被后续 lambda 按值捕获；被引用的外层普通 var 仍仅在原地使用，跨真实 lambda
仍拒绝。Mem 的剩余出口与控制边界保持 B7 的未完成状态，本提案不声称修复 #847。

下面是**语义示意**，P/e/D/T/F/B/K 是元变量，K 含余下语句和原 block 尾值。
它不是文本宏或可编译示例；每次进入匹配只求值 e 一次，不重复调用来源。

```text
let P = e else { D }; K
  => match e { P -> { K }, _ -> { D } }

if let P = e { T } else { F }
  => match e { P -> { T }, _ -> { F } }
if let P = e { T }
  => match e { P -> { T }, _ -> () }

while let P = e { B }
  => while true {
       match e { P -> { B }, _ -> break }
     }
```

while-let 每次尝试都重新求值 e，包括最后一次失败；失败退出，不跳过失败后继续取值。
body 的 continue 回到下一次 e，break 退出本源码循环；嵌套循环仍取自己的目标。
header 的控制上下文须在展开前确定，不能因 e 被移进生成的 while 体而改绑原有跳转。
let-else 的 K 移入成功臂仅用于说明控制流：其 symbol、重复声明边界和源 span 仍属于
原 block，不创建 lambda，不捕获原来可直接访问的 var，不改变 return 的所属函数。

现有 match lowering 已一次保存被检值，并使用内部一次性循环；它刻意不把该循环设为
用户 break 的目标（[selfhost/src/ir/lower.dawn:4799][l-match]）。现有 while lowering 把
每轮条件变为显式 break（[selfhost/src/ir/lower.dawn:5122][l-while]）。拟复用这两个 seam，
不新增后端 opcode。**不能用 Core 的 `diverges` 代替 else 的类型证明**：它只检查部分
跳转形状，并非所有 Never 调用的判定器（[selfhost/src/ir/core.dawn:773][l-diverges]）。

## 六、诊断与实现后的语义验收

下表的英文短语是建议诊断，不是已登记的诊断编号；主要 span 指向作者写的 token，
不暴露合成 match、循环或临时 symbol。已有 pattern 错误优先，不追加误导性的穷尽性错误。

| 输入 / 场景 | 拟议验收 |
|---|---|
| 普通 `let Some(x) = e`，没有 else | 保持 B2 的拒绝；提示 `use match or add an else block that does not return`。 |
| else 是 Unit / 普通值 | 在 else block 报 `let-else branch must not return normally`，提示合法 return、loop jump 或 Never 调用。 |
| else 中引用新 x | 按外层解析；无外层 x 则在该引用报未定义，不把成功 binding 加入建议池。 |
| 非法 return、跨 lambda 的 break/continue | 先报原控制边界错误，抑制其后派生的 Never 错误。 |
| 同 scope 重名、or 各支名字/类型不一致、构造器不可见 | 复用 B1/B2 的诊断与源码位置，不因展开增加 scope 而放行。 |
| usefulness 超预算 | 沿用 B2 的 fail-closed complexity diagnostic，不猜测 pattern 是否完备。 |
| header 的 `&& let` / `\|\| let` / 逗号 / guard | 在不支持的连接 token 报错，建议嵌套或 match；恢复到本构造的 body/else 边界。 |
| `var` 变体、pattern 标注、let-else 未括起的 `}` initializer | 直接说明受限形式和替代写法，不等到后续 `{` 报错。 |
| e 有副作用、失败一次、嵌套 continue/break | 用显式期望的调用序列验每次尝试一次、失败退出、目标不被合成循环截获。 |
| else 发 io / 具名效果；成功值为带域闭包或聚合 | 保留原效果诊断及依赖路径；新增语法与手写 match 的接受/拒绝一致，覆盖别名与分支合流。 |

## 七、fmt 与 LSP 验收表

以下均是未来实现的验收项。当前 fmt 会把行首 else 对齐到先前 if，并以两空格输出
缩进（[selfhost/src/front/fmt.dawn:840][f-else]）；LSP 分别遍历结构性 let 和 match 臂的
局部绑定（[selfhost/src/lsp/lspq.dawn:4977][q-let]、[selfhost/src/lsp/lspq.dawn:4675][q-arm]）。
这些入口需要显式扩展，现有行为不等于已能识别新语法。

| fmt 输入 / 位置 | 拟议接受结果 |
|---|---|
| 三种单行头、嵌套 body、else-if-let | 关键字之间单空格，`=` 两边单空格，body 两空格；不改成其他控制形式。 |
| let-else 的 else 在下一行，中间有注释 | else 与所属 let 对齐，注释次序不变，不对齐到 initializer 内部的 if。 |
| 多行 e、递归 record/list、行首 or 的 `\|` | 保持 pattern 结构、括号与必要换行；解析后结构不变。 |
| 所有成功格式化输入 | 连续两次 fmt 字节相同；不输出条件链、不移除 disambiguation 括号。 |

| LSP 功能 / 光标位置 | 拟议接受结果 |
|---|---|
| pattern 声明位与限定构造器 | fresh-name 位置不混入外层值；嵌套构造器按类型补全，限定名只列可见构造器。 |
| e、D/F、else-if 与成功体、构造之后 | completion 严格服从第三节 scope 表；失败路径不能泄漏新 binding，恢复中的缺失 token 也一样。 |
| hover / definition / references / rename | 构造器跳到真实声明；成功 binding 指向 pattern span；or 只登记 canonical symbol，保留各 alternative 的来源映射。 |
| 遮蔽、重复声明与 rename 冲突 | 使用原源码 scope；let-else 的后续引用属于新 symbol，外层同名引用不被误改。 |
| diagnostic 与 semantic token | 与 CLI 同样拒绝非 Never else；token 区分构造器与声明名，位置仅来自用户源码。 |
| 未完成 `if let` / `let P = e else`、多行编辑 | 返回有界恢复结果和可定位诊断；不崩溃、不提供合成临时名字、不保留旧成功绑定。 |

## 八、落点与实施边界

未来实现拟先在 `front/ast`、parser 和 typed tree 保留三种源节点及独立 P/e/else span；
checker 按源码 scope 检查成功绑定、失败分支与 K，再在共享 lowering 生成 match/while。
不能在 parse 阶段丢掉 let-else 的原 scope，也不能用回调搬运 K。随后接 fmt、LSP
查询与 rename/token 路径，才可声称语法完整。验收须包括上述正反例、双后端的显式期望、
格式幂等与 LSP scope 边界，不能只有等同于展开器实现的快照。

本次仅交付该 proposed 文档及索引；不添加源码、examples、corpus 或门禁步骤，不更新
spec 的现行语法。本文无独立英文正本，也不修改任何已有双语文档，故没有翻译摘要更新。
所有未实现源码 fence 均按现有 doc-check 的 `skip-check` 加具名原因；文法和元变量展开
用 text fence，不能把文档检查通过解释为新语法编译通过。

[s-bind]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1122
[s-pattern]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1833
[s-if]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1458
[s-exhaust]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1872
[s-loop]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1486
[s-never]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L355
[s-eff]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1893
[s-effrule]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1934
[s-closure]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1450
[s-capture]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1969
[s-header]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/docs/spec.md#L1185
[c-example]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L2602
[c-declare]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L522
[c-let]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L9323
[c-or]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L3549
[c-letpat]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L9391
[c-if]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L6203
[c-match]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L14403
[c-while]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L9508
[c-jump]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L2854
[c-jumpty]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L6136
[c-block]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L9251
[c-panic]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/types.dawn#L4743
[c-exit]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/types.dawn#L5094
[c-typeuse]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/cx.dawn#L2219
[c-fnbody]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L16150
[c-effunion]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/types.dawn#L648
[c-eff]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L582
[c-applyeff]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L9242
[c-capture]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/checker.dawn#L7507
[c-values]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/check/value_capture.dawn#L87
[a-stmt]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/front/ast.dawn#L466
[p-let]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/front/parser.dawn#L2648
[p-while]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/front/parser.dawn#L2706
[p-if]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/front/parser.dawn#L3836
[l-match]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/ir/lower.dawn#L4799
[l-while]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/ir/lower.dawn#L5122
[l-diverges]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/ir/core.dawn#L773
[f-else]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/front/fmt.dawn#L840
[q-let]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/lsp/lspq.dawn#L4977
[q-arm]: https://github.com/dawnop/dawn-lang/blob/81ebc86d7/selfhost/src/lsp/lspq.dawn#L4675

## 九、不做的事与原因

- 不实现或宣布支持三种语法：当前交付是待评审设计，实施会触及编译闭包，须另行安排。
- 不做 let chains、guard 关键字、隐式 Optional 解包、let-assert 或 binding operator：
  它们各自增加条件作用域、失败策略或函数边界，超出共享 pattern/match 的单一模型。
- 不做可变条件绑定、参数 pattern、for 的过滤模式、staged 条件模式或带值 break：
  这些涉及独立的可变性、迭代或设备控制协议，不是本次宿主匹配糖的前置条件。
- 不修分支推断、通用 CFG、Mem 剩余出口或控制域问题：分别需要独立语义和实现证据；
  不能借新语法扩大已有接受集或声称旧问题已解决。
- 不给出性能承诺，不添加 benchmark、examples、corpus、CI steps 或运行时设施：
  本次没有性能测量，也没有编译器改动；验收表是未来工作，当前文档检查只核实文档。
