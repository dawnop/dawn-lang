# 参数模式与通配参数设计

> 状态：**proposed**。动码前的调研与方案，尚未评审通过；参数位置的结构模式与 `_`
> 均未实现。本文不修改现行规范，不构成实施排期或已交付声明。

## 一、问题与当前证据

今天可以接收一个 tuple，再在函数体里解构；lambda 也能这样写。参数头却只接受名字，
连「接收但不用」也得起一个普通名字。目标是让参数入口沿用已有绑定语言，同时保持
调用合同明确：一个参数槽接收一个完整值，模式只决定体内如何取用它。

下表关于**当前 Dawn**的定位固定到基点 `15843f9e2`；后文「拟」均为提案。

| 依据 | 现行规范与 selfhost 实现 |
|---|---|
| C1 参数语法 | 命名函数形参必须写类型，lambda 可从上下文取得类型；两者的 parser 都只收 `IDENT`，AST 分别存 `Param.name` 与 `LambdaParam.name`。`_` 是独立 token，因而也被拒绝。[docs/spec.md:621][s-fn]、[docs/spec.md:1420][s-lambda]；[selfhost/src/front/ast.dawn:99][a-param]、[selfhost/src/front/parser.dawn:1713][p-typed]、[selfhost/src/front/parser.dawn:3576][p-lambda]、[selfhost/src/front/lexer.dawn:245][p-wild]。 |
| C2 绑定与模式 | 参数不可变；同一 scope 重名报错。普通结构性 let 用已有 pattern checker，并用 usefulness 证明不可反驳，预算耗尽拒绝；or-pattern 各支名字与类型须一致。[docs/spec.md:1130][s-bind]、[docs/spec.md:1833][s-pattern]；[selfhost/src/check/checker.dawn:513][c-declare]、[selfhost/src/check/checker.dawn:3329][c-pattern]、[selfhost/src/check/checker.dawn:9387][c-letpat]。 |
| C3 arity 与调用 | 函数值最多 8 个显式参数，命名函数直接调用不受此限；没有自动柯里化。具名实参依赖签名中的形参名，函数值没有名字。实参按写序求值。[docs/spec.md:1210][s-call]、[docs/spec.md:1422][s-arity]；[selfhost/src/check/checker.dawn:7862][c-lambda]、[selfhost/src/check/types.dawn:1641][t-slots]。 |
| C4 默认值 | 只在顶层函数开放，必须纯；可读前面的形参，不可读自己或后面的形参。写出实参先求值，再按声明序求缺省值；函数作值时丢失默认值。[docs/spec.md:638][s-default]；[selfhost/src/check/checker.dawn:10948][c-arrange]、[selfhost/src/check/checker.dawn:15797][c-defaultsig]、[selfhost/src/check/checker.dawn:15862][c-default]。 |
| C5 入口 | 命名函数 `function_entry` 和 `check_lambda` 分别声明参数符号；TAST 已有 `TSLetPat`，无需先假设新的后端模式指令。[selfhost/src/check/checker.dawn:16134][c-entry]、[selfhost/src/check/checker.dawn:7976][c-lambind]、[selfhost/src/check/tast.dawn:318][a-letpat]。 |
| C6 捕获 | 闭包按值捕获，普通 var 不可捕获。V/C、类型 support 与见证 W 分开；实际依赖传播已实现，域出口与控制边界仍有 K4 余项。[docs/spec.md:1450][s-closure]、[docs/spec.md:1969][s-capture]；[selfhost/src/check/value_capture.dawn:22][c-symbol]、[selfhost/src/check/value_capture.dawn:87][c-value]、[selfhost/src/check/checker.dawn:8003][c-environment]。 |
| C7 读者签名 | AST 留存默认值源码；`sig_render_parts` 按参数槽拼名字、类型和默认值，`dawn doc` 与 LSP 共用它的渲染链。[selfhost/src/front/ast.dawn:104][a-defaultsrc]、[selfhost/src/check/types.dawn:3377][t-render]、[selfhost/src/doc.dawn:340][d-sig]、[selfhost/src/lsp/lspq.dawn:1420][l-hover]、[selfhost/src/lsp/lspc.dawn:1622][l-sighelp]。 |

## 二、语言比较与选择

外部资料经 websearch 查阅于 2026-12-11；下面是设计取舍，不是 Dawn 现行规则。

| 语言 | 相关合同与取舍 |
|---|---|
| Rust | 命名函数参数是不可反驳模式；closure 同规，类型标注可省。采用这条统一准入原则，但不引入 Rust 的借用绑定模式。[Functions](https://doc.rust-lang.org/reference/items/functions.html#function-parameters)、[Closure expressions](https://doc.rust-lang.org/reference/expressions/closure-expr.html) |
| Swift | 参数的 argument label 与体内名字分开；`_ name` 去掉的是调用标签，不是丢弃值。函数类型区分一个 tuple 参数与两个参数。采用槽与 tuple 的区分，首版不增加第二套外部标签语法。[Functions](https://docs.swift.org/latest/documentation/the-swift-programming-language/functions/#Function-Argument-Labels-and-Parameter-Names)、[Types](https://docs.swift.org/swift-book/ReferenceManual/Types.html#Function-Type) |
| Kotlin | lambda 可以解构一个参数，解构仍占一个参数；其机制调用 `componentN()`，`_` 跳过对应调用。这不是 Dawn 的结构模式语义；采用 arity 纪律，不引入可重载提取函数。[Destructuring declarations](https://kotlinlang.org/docs/destructuring-declarations.html)、[规范中的 lambda](https://kotlinlang.org/spec/expressions.html#lambda-literals) |
| Gleam | 维护者在 2025-09 的讨论中拒绝参数解构，理由是可在体内匹配，不增加重复能力。具名实参可以有独立外部标签；调用表达式中的 `_` 另有生成匿名函数的 capture 语法。本案选择扩展已有模式的绑定位置，仍保留体内解构作为稳定调用标签的写法；参数 `_` 不扩展为调用占位符。[参数解构讨论](https://github.com/gleam-lang/gleam/discussions/1451)、[Labelled arguments](https://tour.gleam.run/functions/labelled-arguments/)、[Function captures](https://tour.gleam.run/functions/function-captures/) |
| OCaml | `fun` 的参数可用模式，多参数形式展开为柯里化函数；匹配失败抛 `Match_failure`。借鉴共享模式，不接受隐式匹配异常或自动柯里化。[Expressions](https://ocaml.org/manual/5.4/expr.html) |
| Haskell | lambda 参数也是模式，整组绑定必须线性；翻译为 case，匹配失败得到 bottom。采用整组重名拒绝与共享匹配模型，不引入惰性 `~` 模式或部分函数入口。[Haskell 2010 §3.3](https://www.haskell.org/onlinereport/haskell2010/haskellch3.html#x8-260003.3)、[§3.17](https://www.haskell.org/onlinereport/haskell2010/haskellch3.html#x8-590003.17) |

**建议：所有有 Dawn 函数体的命名函数与显式 lambda 共用不可反驳参数模式。**
选择尺度是语言纯度与架构优雅：复用结构匹配与已存在的纯度判断；入口没有隐式失败、
提取器调用或新控制效果；签名中的参数槽与体内绑定分开。仅给 lambda 加 tuple 特例会
复制规则；允许任意模式并在失败时 panic，则会使一个普通入口暗藏部分性。这里均不采用。
本文没有性能测量，也不提出编译或运行速度收益。

## 三、拟议语法、arity 与绑定

与[条件模式绑定设计](conditional-pattern-design.md)共享同一个 P：沿用 C2 的递归
构造器、限定构造器、记录、tuple、list 和 or-pattern 文法；不包含 match 臂的外层 guard。
两篇均是 proposed，共享文法不表示条件语法必须先实现。差别在准入：条件入口允许失败，
参数入口与普通结构性 let 一样，必须证明覆盖完整参数类型。

```text
named_parameter  := P ":" Type ["=" Expr]
lambda_parameter := P [":" Type]
lambda_head      := "(" [lambda_parameter {"," lambda_parameter}] ")"
                  | identifier | "_"
```

这里 `=` 只在 C4 已允许默认值的声明中开放。类型标注作用于**整个槽**，不在叶绑定上
增加新标注文法。命名函数（包括局部函数）仍须写参数类型，lambda 仍按期望函数类型推断；
类型未知时不能靠一个 tuple 模式发明多态参数类型，报「无法推导参数槽类型」，要求标注。

<!-- doc-check: skip-check 提案中的参数模式与通配参数尚未实现。 -->
```dawn skip-check
fn first((x, _): (Int, Int)) -> Int = x
let first_value = ((x, _): (Int, Int)) => x
let two_values = (x: Int, y: Int) => x + y
let ignore = (_: Int) => 0
```

`first` 与 `first_value` 都是一元 `fn((Int, Int)) -> Int`；`two_values` 是二元。
`(x, y) => e` 仍是两个参数，`((x, y)) => e` 才是一个 tuple 参数。
`() => e` 仍是零参数；若要接收 Unit 槽，用 `(_: Unit) => e`，不把空参数表当 Unit 模式。
复杂 P 必须放在 lambda_head 的外层圆括号内；`_ => e` 是一元，不能读 `_`。
尾块也消费同一头部，例如 `{ ((x, _)) => x }` 为一元，`{ (x, y) => x }` 为二元。
保留现有 `)` 与 `=>` 同行判定及 if/while 条件禁裸 lambda 的边界（C1、C3）。

每个槽，包括 `_` 和没有叶绑定的模式，都占一个显式参数；8 参数函数值边界按槽数计算。
不展开 tuple、不自动柯里化、不删除忽略槽；UFCS/管道仍占第一个槽，尾块仍填最后一个槽。
传给 `_` 的表达式照常求值一次，IO、panic 与求值顺序不因忽略而消失。

所有叶绑定不可变，进入该函数自己的参数 scope。拟在整张参数表上检查重名：
`((x, x): (Int, Int))` 与 `((x, _): (Int, Int), x: Int)` 都报错；不同槽不互相遮蔽。
重复 `_` 合法，它没有符号、definition、rename 或捕获。嵌套函数参数可按既有 scope
规则遮蔽外围绑定；局部递归函数的自身名字沿用现有规则。
or-pattern 每个 alternative 内禁止重名，各支仍须绑定同名同型的集合，首支提供 canonical
绑定；这不把不同 alternative 中的同名算成重复声明。

## 四、不可反驳性与拒绝合同

先确定完整槽类型 T，再用共享 `check_pattern` 检查 P，然后复用普通结构性 let 的
usefulness 查询：是否存在 T 的值不被 P 覆盖。存在则拒绝，不生成 panic 分支；
复杂度预算不足也拒绝，不能把 unknown 当作已证明。按声明类型检查，不因为某次调用
恰好传 `Some(1)` 就接受 `Some(x): Option[Int]`，也不因函数私有而放宽。

| 参数形状 | 拟议结果 |
|---|---|
| `x: T`、`_: T`、`(x, _): (A, B)` | 接受；前提是 T 本身在参数位置合法。 |
| `Point { x, .. }: Point`、单构造器 `Wrap(x): Wrap[Int]` | 子模式不可反驳且表示可见时接受；不穿透 opaque 边界。 |
| `Some(x): Option[Int]`、`0: Int`、`[x, ..rest]: List[Int]` | 拒绝，分别漏掉 None、其它整数与空表。建议先绑定名字再写显式 match。 |
| `[]: List[Int]` | 拒绝，漏掉非空表；不能因默认值是空表而放宽。 |
| `(true \| false): Bool` | 接受；证明的是整个 alternative 集合，不逐支要求不可反驳。 |
| `(Some(x) \| None): Option[Int]` | 拒绝，各支绑定集合不一致，即使覆盖全部构造器。 |
| `P if cond`、类型不匹配、重复绑定 | 分别报参数不能有 guard、模式类型错误、重名；不延迟到运行期。 |

函数体内需要可恢复的筛选时使用 match；条件模式提案若获采纳，也可在体内提供显式
失败路径。不能用参数模式偷偷返回 None、跳过回调或增加一个效果行。

## 五、具名实参与默认参数

拟按槽保存调用名字：根模式为单个绑定（去掉分组后）时，沿用它的名字；根为 `_`
或结构模式时，该槽**仅可按位置传入**。结构模式里的 `x` 不是调用标签，record pattern
的字段名也不是调用标签。`first(x = 1)` 拒绝，不把一个槽拆成多个参数。
不推导「第一叶名字」作标签，也不新增 `label P` 或 as-pattern。需要稳定标签的公开 API
继续写 `pair: (Int, Int)`，在函数体里解构。把原来的 `pair` 改成结构参数会撤销 `pair =`
调用能力，属于源码 API 变化；不能以机器调用形状相同宣称兼容。
具名查找应跳过无名槽，缺参诊断用「parameter 1」这样的序号，不暴露内部临时名字。

默认值拟附着于整个槽，规则如下：

1. `P: T = e` 的 e 必须是 T、必须纯；缺省时生成一个完整值，再解构。仍仅顶层函数允许。
2. 第 k 槽的默认值只看得见前 k 个槽的叶绑定；自身模式的全部名字及后面各槽的名字
   均未入 scope。先收集整张表的叶名与槽归属，为未解析名字提供自身/前向引用诊断。
   默认值内部的局部量可遮蔽；已经解析到同名模块成员的引用仍是模块引用，延续
   [selfhost/src/check/checker.dawn:15908][c-defaultrefs] 的边界，不按拼写一概判成参数引用。
3. C4 的 thunk 仍接收前 k 个**完整槽值**，不是前面所有叶绑定；thunk 内用共享入口逻辑
   解构前缀。它保留父函数的类型、Scope/Capture 参数与见证合同，不从叶数推导 ABI。
4. 写出实参仍先按写序全部求值，随后缺省值按槽的声明序求值。后面默认值引用前面
   的叶绑定，也只读已经求出的完整值；主函数体入口再解构，不重算实参或默认值。
5. `caller()` 仍只允许整个默认值是它本身，类型必须为 Loc，沿用调用位置特例。
   函数当值后仍需全部槽值，既不保留默认值，也不保留调用名字。

<!-- doc-check: skip-check 提案中的结构参数默认值尚未实现；这里只展示声明及调用合同。 -->
```dawn skip-check
fn total((x, y): (Int, Int) = (1, 2), scale: Int = x + y) -> Int =
  (x + y) * scale

total()                   # 缺省为 (1, 2)，scale 为 3
total((2, 3), scale = 4)   # 一个 tuple 槽与一个具名槽
```

无名槽有默认值时也可整体省略，例如上例 `total(scale = 4)`；不可传 `x = 2`。
无默认值的无名槽若未填，仍报缺参；位置前缀不能跳槽。`_: Int = pure_expr()` 的省略
调用仍执行默认值一次，即使结果没人用；`_` 不自动让参数变成可选。

## 六、捕获类型、效果与展开

拟将入口看作「接收完整值，做不可反驳绑定，执行原函数体」。模式本身不调用用户提取器，
不产生效果；调用方的实参效果、默认值的纯度与函数体效果继续分别检查。
参数不是创建 lambda 时的外围捕获；实际调用前不存在任何参数叶的值。

捕获检查必须发生在模式展开可见的阶段，不能先把参数的域依赖抹掉，再补一个 let。
叶绑定类型保留原来的 Scope/Capture 实参与字段类型；内部槽符号承接完整参数合同。
在体内创建 `() => x` 时，使用 C6 的 V/C、W 与环境依赖规则，结果必须与手写
`pair: T` 后在体内 `let P = pair` 再创建闭包相同。or-pattern 的 canonical 绑定需要
合并所有可达取值路径的依赖，不能只取第一支的来源。

`_` 不建立可捕获的值，但也不删去参数类型、调用行、Scope 键或见证 W。
参数含 `I64Buf@s` 的空环境函数，不能因此变成不含 s 的公开箭头；反过来也不能把
普通隐藏环境里的 type-only support 当成新的实际值依赖。沿用 C6 已区分的规则，
不借本提案宣称域消解、格子或 continuation 的剩余问题已经解决。

拟复用现有 TAST `TSLetPat` 与原来的 lowering：每槽保留一个内部不可拼写的参数符号，
函数体前插入按声明序的解构。普通名字可直接沿用原参数符号，通配槽只保留机器参数。
两后端、comptime、自尾调用的回跳入口都必须执行相同绑定合同；尾递归更新完整槽后
重新建立叶绑定，不能绕过入口或拿叶绑定当下一轮实参。
这是待实现的展开要求，尚未证明现有各 pass 可以原样使用。

## 七、文档签名与编辑器合同

当前 `Sig.param_names` 同时承担调用名与展示名（C7）。拟分开三种信息：每槽类型、
可选调用名、可渲染模式。它们按槽一一对齐；默认值文字继续使用已有源码留存与
`default_display`，模式文字由共享 AST/fmt 规则规范化，不存合成变量的源码片段。
导出接口必须保留这些信息及绑定跨度，不能从 body 反推；缺少元数据不能猜一个标签。
现有 `@s`、`^c` binder、捕获上界与完整效果行继续由类型渲染器保留；模式显示不能
用叶类型替换完整槽类型，也不能把有捕获上界的函数显示成空捕获函数。

| 读者或操作 | 拟议输出与约束 |
|---|---|
| `dawn doc`、函数名 hover | 都显示 `fn first((x, _): (Int, Int)) -> Int`；`total` 显示完整模式、类型及 `= (1, 2)`、`= x + y`。不显示内部槽符号。 |
| 函数值 hover | 显示 `fn((Int, Int)) -> Int`，不带模式名字或默认值；lambda 的推断类型同理。 |
| 叶绑定 hover / definition / rename | `x` 显示字段类型，definition 指向模式中的声明；同名外围值不混淆。rename 仅按解析到的绑定身份编辑；record shorthand 继续按既有字段与绑定双重身份处理。 |
| `_` | 无局部变量 hover、补全、definition 或 rename；不把通配变成可引用变量。 |
| signature help | 整个 `(x, _): (Int, Int)` 是一个参数 label 区间；activeParameter 按槽定位。嵌套逗号不能拆槽。具名补全与 inlay 名字只使用可选调用名。 |
| fmt / 错误恢复 | 命名函数、普通 lambda、尾块共用模式格式；保留双层括号所表达的 arity。未闭合模式应在该槽恢复，不能把后续声明误报为参数。 |

公开结构模式可写出的构造器本身也必须对调用者可见；opaque 的私有表示不能借 doc
泄露。模式叶名改动不改变函数类型；它仍会改变文档，且可能改变后续默认值中的引用，
应由真实符号解析检查。API 快照消费者需区分调用标签变化与模式局部改名。

## 八、拟议落点与验收

未来若获批，parser/AST 应让 `Param` 与 `LambdaParam` 共享参数模式载荷及跨度；
`typed_params` 的其它调用者必须显式选择准入政策，不能自动放开 effect operation 等
没有普通函数入口的位置。checker 共用槽类型、重名、不可反驳性和入口绑定逻辑，
并接入 default thunk 与局部递归函数；`types.Sig`、doc、fmt、LSP 一起消费分离后的元数据。

首版拟涵盖顶层/局部命名函数、impl 方法、trait 默认方法体及显式 lambda，保持有体
函数的一致性。没有 Dawn body 的 trait 签名及 extern 声明只接受名字或 `_`：它们无处
执行结构绑定。trait 调用标签仍由 trait 声明决定，impl 模式仅决定局部绑定；两者类型
与 arity 仍须一致。默认值位置仍限 C4，不能随共享 parser 自动扩围。
effect operation、handler 臂、`with` 的绑定头另有合同，本提案不改其文法。

| 后续验收组 | 必须区分的正负结果 |
|---|---|
| 解析与类型 | 顶层/局部 fn、lambda、尾块接受相同不可反驳模式；保留零参、双参和一 tuple 槽区别；未推导类型、guard、opaque 穿透和缺失类型标注拒绝。 |
| 模式与绑定 | tuple/record/单构造器和穷尽 or 接受；Some、空/非空 list、字面量拒绝；跨槽重名拒绝、重复 `_` 接受、or 绑定不一致和复杂度耗尽拒绝。 |
| 调用与默认 | 忽略实参的 IO/panic 仍执行一次；有名/无名混合、缺槽、重复落槽、UFCS/管道/尾块一致；前缀叶引用合法、自身/前向引用非法；默认 thunk arity 按槽且跨模块一致。 |
| 捕获与运行 | 参数模式与体内手写解构在 JVM/native/comptime 结果一致；自尾递归重新绑定；泛型 Capture、scoped input、真实资源与 W 不丢失；闭包创建不提前求参数。 |
| 读者 | doc/hover 同签名、函数值无标签/默认值、叶绑定解析准确；signature help 整槽区间、仅有名槽补全、fmt 幂等且不改 arity。 |

这些是实施验收要求，本文没有新增或运行这些尚未实现特性的测试。

## 九、未做什么，以及为什么

- **没有实现语法、checker、lowering 或工具输出**：这是待评审设计，当前只提交文档；
  不改 spec，也不新增 examples、corpus 或门禁步骤。
- **没有 refutable 参数、guard、惰性模式或隐式 panic**：函数入口没有失败分支，失败应在体内显式处理。
- **没有独立外部标签、as-pattern 或可重载提取器**：现有「名字参数 + 体内解构」能保持公开标签，
  不为省一条 let 再增加绑定与调用文法。
- **没有 lambda/局部 fn 默认值、自动柯里化、参数展开或 var 参数**：这些会改变现有函数值、求值与可变性合同，超出共享模式的范围。
- **没有扩大 effect/handler/with 的绑定头，也没有解决 K4**：它们的证据、续延及域出口义务独立存在，参数模式不能替代证明。
- **没有性能结论或实施排期**：仅有源码与语言合同分析，尚无实现及测量，不能宣称收益或交付。

[s-fn]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L621
[s-lambda]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1420
[a-param]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/front/ast.dawn#L99
[p-typed]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/front/parser.dawn#L1713
[p-lambda]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/front/parser.dawn#L3576
[p-wild]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/front/lexer.dawn#L245
[s-bind]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1130
[s-pattern]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1833
[c-declare]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L513
[c-pattern]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L3329
[c-letpat]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L9387
[s-call]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1210
[s-arity]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1422
[c-lambda]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L7862
[t-slots]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/types.dawn#L1641
[s-default]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L638
[c-arrange]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L10948
[c-defaultsig]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L15797
[c-default]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L15862
[c-entry]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L16134
[c-lambind]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L7976
[a-letpat]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/tast.dawn#L318
[s-closure]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1450
[s-capture]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/docs/spec.md#L1969
[c-symbol]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/value_capture.dawn#L22
[c-value]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/value_capture.dawn#L87
[c-environment]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L8003
[a-defaultsrc]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/front/ast.dawn#L104
[t-render]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/types.dawn#L3377
[d-sig]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/doc.dawn#L340
[l-hover]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/lsp/lspq.dawn#L1420
[l-sighelp]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/lsp/lspc.dawn#L1622
[c-defaultrefs]: https://github.com/dawnop/dawn-lang/blob/15843f9e25834d4fd0f2cc742eb48d3cf1b32e7c/selfhost/src/check/checker.dawn#L15908
