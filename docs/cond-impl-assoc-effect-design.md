# 条件 `impl` 关联效果转发设计

> 状态：current

## 1. 动机与问题边界

现行规范在 `docs/spec.md` §3.5（算术 trait、位运算 trait 与「关联效果」）要求 `impl` 的关联效果绑定 `effect E = !X` 右侧只能写单个 ground 效果原子（`!()`、`!io`、单个具名效果或 `!Mem[s]`），禁止引用条件 `impl` 自身类型参数的关联效果投影 `!T.E`，也不允许在条件 `impl` 中叠加多个效果原子。

这一限制导致如下自然且常见的组合类型无法通过算术或 staged trait 转发效果：

```dawn
type Pair[T] = { x: T, y: T }

impl[T: Add] Add[Pair[T]] {
  effect Add = !T.Add
  fn add(a: Pair[T], b: Pair[T]) -> Pair[T] !T.Add =
    Pair { x = a.x + b.x, y = a.y + b.y }
}
```

同样，多类型参数组合类型（如 `Both[A, B]` 写 `effect Add = !A.Add !B.Add`）与在转发基础上叠加自身效果的包装类型（如 `IoWrap[T]` 写 `effect Add = !io !T.Add`、`Logged[T]` 写 `effect Add = !Trace !T.Add`）也无法表达。

另一方面，Dawn 的条件 `impl` 本身已经具备两项现成底座，使本次放宽无需任何运行时结构改动：

1. **条件 `impl` 主体头严格结构递减**（`docs/spec.md` §3.5「主体形状」）：主体必为一个类型构造器作用于互不相同的 `impl` 自身类型参数，每个参数都是主体的真子项，因此对 `!T.E` 的急切归约与关联类型投影 `T.Item` 一样必然终止。
2. **关联效果槽位已统一承载证据包**（`types.ev_pack_adt`、`checker.evidence_pack`、`lower.ev_from_pack`）：关联效果在 trait 方法字典边界与调用点本来就以单个擦除 `ev_pack` 传递，零个、单个或多个具名效果（含按 scope 键区分的 `Mem[s]`）都可以无损打包并在桥接点按 `label_key` 或 `ev_get_scoped` 提取，转发到子投影时则直接透传该 `ev_pack`。

## 2. 语法与解析策略

- **保留非条件 `impl` 与 `trait` 默认行的既有单原子限制**：`trait` 成员默认行 `effect E = !X` 没有类型参数，继续仅接受 `!()` 或单个 ground 原子；非条件 `impl`（无类型参数列表）继续拒绝多原子绑定（如 `effect E = !io !Ask`），保持既有语法语料负控零变动。
- **放宽条件 `impl` 的 `effect E = ...` 绑定**：在 `impl[...]` 体内的 `impl_eff_bind` 中允许：
  - 空行 `!()`（不可再叠加其它 `!`）；
  - 单个受约束类型参数投影 `!T.E`；
  - 多个堆叠 `!atom` 组合，例如 `!io !T.Add`、`!Trace !T.Add`、`!A.Add !B.Add`。
- 非条件 `impl` 继续在解析期拒绝 `!T.E` 与多原子绑定，保持既有 `front/parser_test.dawn` 与 `scripts/grammar-corpus/reject/` 负控零变动；条件 `impl` 若引用不在作用域内的类型名（如 `!Z.Add`），则由检查器 `resolve_eff_assoc` 给出明确的「类型参数不在作用域」诊断。

## 3. 检查器与急切归约规则

1. **绑定解析（`selfhost/src/check/passes.dawn`）**：
   - `resolve_impl_eff_row` 逐原子解析条件 `impl` 的绑定行：接受 `!io`、`!Mem[s]`（须满足现有捕获契约）、当前模块可见具名效果以及经 `resolve_eff_at` / `resolve_eff_assoc` 解析的投影 `!T.E`，再以 `eff_union` 合并为规范有序的 `Eff`。
   - 对未受对应 trait 约束的类型参数（如 `impl[T] Add[Wrap[T]] { effect Add = !T.Add }`）、未知关联效果名（`!T.Missing`）、多约束歧义以及效果变量（`!e`）全部 fail-closed 报错；并断言每个解析出的 `EffAssoc` 主体都属于该 `impl` 的 `impl_tvids`（结构严格小于 `impl` 主体头）。
2. **方法签名 ABI 守卫（`impl_method_sigs`）**：
   - 与既有 `eff_labels(want_eff) != eff_labels(eff)` 规则完全对称：经该 `impl` 的 `eff_bindings` 归约后，`want_eff` 中来自该 `impl` 类型参数的每个投影（`av != trait_tvid`）对应方法签名里的一个隐藏擦除证据槽位，方法声明必须精确写出这些投影，不可静默省略（否则 devirtualized `CImpl` 调用与方法定义参数个数错配）。
   - 若绑定本身解析失败而留下未归约的 trait 主体投影（`av == trait_tvid`），不触发重复级联报错。
   - `!io` 不占用证据槽位，因此 `want_eff = !io !T.Add` 时纯体方法写 `!T.Add` 仍满足 `eff_subsumes` 与证据槽位精确匹配。
3. **共享递归急切归约（`check/trait_contract.dawn`、`check/checker.dawn`、`lsp/lspeval.dawn`）**：
   - `trait_contract.reduce_eff_impls` 统一承担调用点与 LSP 内联求值的关联效果归约：当主体落在具体构造器（如 `Pair[Pair[Int]]` 或 `Both[Int, DevNum]`）上时，查找 `impl_at(impls, tid, t)`，做 scope 实例化后把 `ii.tparams` 映射到 `type_args_of(t)` 并递归归约绑定行，直到所有具体主体完全落为 ground 行、所有刚性变量保留为调用方作用域内的 `!U.E` 投影。
   - 内置活跃集合 `(tid, subject, member)` 环路守卫与深度上限 `64`，即使面对损坏的 impl 表也保证 fail-closed 终止。

## 4. 降级、双后端与 LSP 对齐

- **Core IR 降级（`selfhost/src/ir/lower.dawn`）**：
  - `impl_ev_sources` 在既有的 `evidence_labels(pabi)` 与 `eff_vars(pabi)` 映射之后新增 `eff_assocs(pabi)` 映射：对 impl 方法签名 `pabi` 中的每个转发投影 `pa`，在 trait 签名 `sabi` 的关联效果槽位中找到通过 `imp.eff_bindings` 引入 `pa` 的槽位索引 `src`，以 `via = -1` 直接透传该擦除 `ev_pack`。
  - 当条件 `impl` 绑定混合行（如 `!Trace !T.Add`）或多参数并集（如 `!A.Add !B.Add`）时，调用点通过既有 `checker.evidence_pack`（使用 `ev_append` 串联）把所有所需证据打包进 trait 的单个擦除槽位；在 `CImpl` devirtualization 与字典 `make_bridge` 处，`impl_ev_sources` 从同一个 `ev_pack` 中既可按 `label_key` 提取 `!Trace`，又可将完整 `ev_pack` 透传给 `!T.Add`、`!A.Add`、`!B.Add` 供内层字典继续按各自 `label_key` 提取。
- **JVM 与 Native 后端**：
  - 零运行时结构改动，零字典槽位扩张：`jvm/emit.dawn` 的 `CImpl` 原本就按 `nev(pabi) - evidence_label_count(pabi)` 为 `eff_vars` 与 `eff_assocs` 生成对应个数的擦除 `Object` 参数，`c/emitc.dawn` 则直接按 `cargs` 传递 `void*`，双端天然一致。
- **LSP 对齐（`selfhost/src/lsp/lspeval.dawn`、`selfhost/src/lsp/lspq.dawn`）**：
  - `lspeval.trait_call_row` 改走共享递归归约 `trait_contract.reduce_eff_impls`，使具体组合表达式（如 `Pair { x = 1, y = 2 } + Pair { x = 3, y = 4 }`）在悬停求值中正确识别为纯表达式。
  - `lspq.offer_effect_atom` 在处理投影 `!T.E` 时识别 `q.tps` 中的类型参数 `T`，为悬停与定义跳转提供准确的类型参数目标。

## 5. 验证口径

- 编译器内联测试：`selfhost/src/ir/lower.dawn` 覆盖多参数并集 `!A.Add !B.Add` 与混合行 `!Log !T.Add` 的 `impl_ev_sources` 槽位映射。
- 检查器语料：`scripts/checker-corpus/cases/cond_impl_assoc_effect.dawn` 覆盖嵌套纯组合 `Pair[Pair[Int]]`、带代数效果 `Pair[DevNum]`、混合 `!io !T.Add`、泛型转发以及 8 项负控（未处理效果、缺失具名效果、未受约束类型参、未知关联效果名、效果变量、漏写投影、非条件 impl 越界投影）。
- 双端差分与内存检查：`scripts/spike-native/cond_impl_assoc_effect.dawn` 在 JVM、Native 与 ASan+UBSan+LSan 下覆盖纯 `Pair[Int]`、嵌套 `Pair[Pair[Int]]`、自定义代数效果 `Pair[Biased]` 与 `Pair[Pair[Biased]]`、多参数 `Both[Biased, Traced]`、混合 `!Trace !T.Add` / `!io !T.Add`、泛型转发函数及高阶回调 `Apply[Boxed[T]]`。

## 不做的（理由）

- **不放开 `effect E = !(A | B)` 括号并集或非条件 `impl` / `trait` 默认行的多原子绑定**：堆叠 `!atom` 语法已清晰覆盖条件 `impl` 转发与组合需求，保持非条件 `impl` 与 `trait` 默认行的单原子规则可避免破坏既有语法负控并保持「单成员默认对应单一具体效果」的清晰契约。
- **不开放效果变量绑定 `effect E = !e`**：`impl` 头部不声明效果参数，效果变量在 `impl` 作用域内无绑定者，语义上没有对应实体。
- **不在 `docs/spec.md` 中新增类型级或效果级等式约束（如 `T.Add == !()`）**：现有急切归约与消费端行上界检查已满足组合转发，新增效果等式约束会显著扩大求解器复杂度且暂无真实生产阻塞案例。
