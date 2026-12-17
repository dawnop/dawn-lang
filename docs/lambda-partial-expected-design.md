# 泛型高阶函数回调内的局部部分期望传播

> 状态：**current**（2026-12-17 设计并落地，对应 issue #1094）。在不引入推断变量的前提下，
> 将外层泛型调用签名中已完全确定的局部结构（`Option[_]` 或错误类型 `E` 已具体的 `Result[_, E]`，
> 以及期望结果中的完全具体类型分量）单向向下传递给 lambda 体，使泛型事务与回调闭包内可直接写 `?` 与 `Ok(...)`。
> 原有仓库行号指 `a2224ff9d`。

## 1. 问题与双层根因

将 lambda 传给泛型高阶函数（例如 `fn run[T](body: fn() -> Result[T, String]) -> Result[T, String] = body()` 或
`packages/sqlite` 的 `with_tx[T, !e]`），当调用点没有外层期望类型定住 `T` 时：

```dawn
let r = run(() => {
  let x = f()?
  Ok(x + 1)
})
```

在基线 `a2224ff9d` 上同时遇到两层阻塞：

1. **第一层（`check_lambda` 整块丢弃部分期望，`checker.dawn:8180-8217`）**：外层 `infer_call_arg`
   已经把 `Some(fn() -> Result[T_callee, String])` 送达 `check_lambda`，但 `check_lambda` 以
   `is_concrete(cx1, eret)` 做全有或全无判断；因 `T_callee` 尚未绑定，`exp_ret` 坍缩为 `None`，
   导致 `check_propagate_typed` 拒绝 `?`。
2. **第二层（构造器与泛型调用无法按分量播种，`checker.dawn:13100-13111`、`13186-13195`、`11446-11457`、`11524-11533`）**：
   即使放行 `?`，尾表达式 `Ok(x + 1)` 或泛型辅助函数 `wrap_ok(x + 1)` 若收不到部分期望中的 `E = String`，
   仍会报 `cannot infer type parameter(s) E for Ok`；而如果把含未解 `T_callee` 的期望直接交给 `unify_into`，
   `run(() => Err("boom"))` 会把 `T_err` 绑定到自由的 `T_callee` 并向外泄漏。

此外，`is_concrete` 对 `TyFn` 与 `TyAssoc` 刻意短路返回 `true`，因此不能充当「不含任何未解被调变量」的防泄漏守卫
（例如 `Result[fn(T_callee) -> Int, String]`）。

## 2. 设计方案（方案 A）

严格遵守 `docs/spec.md` §1.5 与 §4.6 的无推断变量红线：只把外层签名里已经完全确定的分量向下传播，
未知的 `T` 仍由 lambda 体尾表达式自底向上合成，再在 lambda 返回后经外层调用的 `unify_into` 一次性解出。

1. **严格闭合谓词（`checker.dawn`）**：
   - `is_eff_concrete(cx, e)`：检查 `eff_vars(e)` 中的每个效果变量都属于 `cx.current_eff_vars`，
     且 `eff_assocs(e)` 中的每个关联效果主语都属于 `cx.current_tparams`。
   - `is_fully_concrete(cx, t)`：严格递归检查 `t` 不含未解被调 `TyVar` 或 `EffVar`，对 `TyFn`
     递归检查参数、返回类型与效果行，对 `TyAssoc` 递归检查主语，不再短路。
   - `partial_propagate_ok(cx, eret)`：仅当 `eret` 为 `Option[_]` 或 `is_fully_concrete(cx, E)`
     的 `Result[_, E]` 时为真；`E` 未解的 `Result[Int, E]` / `Result[T, E]` 保持拒绝。
   - `has_partial_structure(eret)`：排除裸 `TyVar`，确保 `fn f[T](g: fn() -> T)` 维持 `body_exp = None`。
2. **安全部分期望播种器 `seed_from_expected`**：
   - 先调用 `unify_into(cx, declared, et, m, em)`，再仅保留满足 `is_fully_concrete` 的新增类型绑定与满足
     `is_eff_concrete` 的效果绑定。
   - 接入 `check_ctor_call` 与 `check_call` 的初始播种和尾部回退播种，同时保证 `Err("boom")`、`None`、
     `Ok(None)` 与 `Result[fn(T) -> Int, String]` 下的 `Err("boom")` 绝不吸收或泄漏自由 `TyVar`。
3. **`LambdaCx` 分离 `expected_ret` 与 `propagate_ret`（`cx.dawn`、`checker.dawn`）**：
   - `expected_ret` 维持原有 `is_concrete(cx1, eret)` 语义，`return` 行为与诊断零变化。
   - `propagate_ret` 在 `eret` 完全具体或满足 `partial_propagate_ok` 时填充，由 `check_propagate_typed` 读取。
   - `body_exp` 在 `exp_ret` 存在时取 `exp_ret`，否则当 `has_partial_structure(eret)` 为真时传入 `Some(eret)`。
4. **分支与 `expected` 消费者防泄漏加固**：
   - `check_if`、`check_staged_if`、`check_match` 将具体期望判据升级为 `is_fully_concrete`，并在部分期望下对
     缺少未绑定类型参数字段的构造器分支（例如 `Err("neg")` 相对 `Ok(x + 1)`）应用等待重排，首分支得出完全具体类型后
     升级后续分支的期望；发散分支（`Never`）不抹掉外层部分期望。
   - `check_num_lit`、`both_lit_expectation`、`check_binary_expr`、`check_list_lit`、`check_tuple_lit`
     均以 `is_fully_concrete` 守卫，防止自由变量进入字面量/算术 trait 解析或容器元素期望。

**分析与成本估算（未实测）**：`XLambda` 在 body 检查完毕后才以完全具体类型构造，Core IR 的 `lower_propagate`
仅消费操作数类型，JVM 与 native 双后端均无需改动。新增谓词与 `seed_from_expected` 仅在带期望类型的检查点做浅层
类型树遍历，无额外回溯或重查。

## 3. 外部语言对照

- **Scala 3（Colored Local Type Inference，POPL 2001）**：用带未知槽位的部分期望原型向下传播已知分量、
  由子表达式向上合成未知分量，无需全局统一变量，与 Dawn 方案最契合。
- **Rust**：依赖全局推断变量，但因 `From::from` 自动错误转换，在 `E` 未固定时仍要求显式标注错误类型。
- **Kotlin / Swift / Gleam**：依赖约束求解器、postponed type variables 或全程序 HM 统一，引入跨语句求解状态，
  不符合 Dawn 规范的局部单向原则。

## 4. 不做的（理由）

1. **在 `E` 未解（`Result[Int, E]`、`Result[T, E]`）时放行 `?`**：不引入推断变量就无法统一多个 `?` 站点与尾部
   `Err` 的错误类型，直接导致不健全；引入推断变量则违背 `docs/spec.md` §1.5。
2. **放宽 lambda 内的 `return` 以接受部分期望**：`return expr` 需要完整的 `assignable` 检查，无法在不引入推断变量
   的前提下校验多处 `return` 的一致性。
3. **只放宽 `?` 而不传 `body_exp`**：无法解决 `Ok(x + 1)` 与 `wrap_ok(x + 1)` 缺 `E` 的第二层阻塞，原复现仍会失败。
4. **直接把部分期望传给 `unify_into` 而不做闭合过滤**：会导致 `run(() => Err("boom"))` 与 `Result[fn(T) -> Int, String]`
   吸收并泄漏外层自由 `TyVar`。
5. **仅在 `check_ctor_call` 硬编码特判 `Ok`/`Err`**：无法覆盖泛型 helper 调用与用户自定义双参 ADT，破坏正交性。
