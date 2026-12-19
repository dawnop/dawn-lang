# `comptime assert` 编译期静态断言设计

> 状态：current

## 1. 背景与动机

Dawn 的 `comptime { ... }` 与 `const` 初始化已经拥有确定性、有界燃料与逻辑内存上限的纯函数求值器 (`selfhost/src/ir/interp.dawn`)。但在工程实践 (GPU 瓦片计划表整除与 2 次幂检查、二进制协议定长头校验、查找表长度一致性) 中, 想要在 `dawn check` 阶段验证一个纯值级不变量, 以往只能写哑常量 `const _INV: Unit = comptime { ... }` 污染模块命名空间, 或把校验推迟到运行期 `panic`。

`comptime assert` 为 Dawn 提供一等、零运行时字节的编译期静态断言: 既可作为模块顶层声明, 也可作为函数体或代码块内的语句出现; 复用现有隔离检查与确定性 `interp.dawn` 求值器; 通过后在 Core IR 降级阶段彻底擦除, 不生成任何运行时分支、符号或字节码/C 代码。

## 2. 语法形态

同时支持模块顶层声明与块内语句, 均采用统一括号形式, 可选第二参数提供自定义错误消息:

```dawn
comptime assert(128 % 32 == 0)
comptime assert(HEAD_DIM % 32 == 0, "head_dim must divide 128")

pub fn kernel_tile(x: Int) -> Int = {
  comptime assert(is_pow2(BLOCK_M), "BLOCK_M must be a power of two")
  x + BLOCK_M
}
```

解析规则与边界:
- 模块顶层: `comptime assert(<cond>)` 或 `comptime assert(<cond>, <msg>)`, 允许在括号内换行。禁止附加 `pub` / `pub(pkg)` 可见性前缀 (因为断言不引入任何导出符号)。
- 块内语句: 位于任意代码块语句位置 (`fn`、`test`、局部块、`if`/`match`/`while`/`for` 块, 以及 `comptime { ... }` 块内部), 与 `comptime { ... }` 表达式通过 `comptime` 后紧跟的上下文词 `assert` 区分, 无语法冲突。
- 表达式位置禁止: `let x = comptime assert(...)` 报明确语法错误, 指出 `comptime assert` 是声明或语句而非表达式。
- 伴生测试文件 (`*.test.dawn`): 允许顶层与块内 `comptime assert`, 便于白盒校验私有常量与纯函数不变量。
- 格式化器 (`dawn fmt`): 词法流中 `COMPTIME` 接 `IDENT("assert")` 接 `LPAREN` 自动按 `comptime assert(...)` 格式化, 往返幂等。

## 3. 类型检查与隔离约束

顶层声明与块内语句共用同一套隔离检查逻辑 (`check_comptime_assert_parts`):
1. 进入 `enter_isolated` 隔离帧, 并清空外层泛型类型参数、捕获参数与效果变量表, 保证断言表达式无法引用外层运行时局部变量、运行时函数参数或未实例化的泛型类型参数。
2. 条件 `<cond>` 按期望类型 `Bool` 检查; 若非 `Bool` (且非错误毒化), 报错 `` `comptime assert` condition must be Bool, got <T> ``。
3. 若提供消息 `<msg>`, 按期望类型 `String` 检查; 若非 `String` (且非错误毒化), 报错 `` `comptime assert` message must be String, got <T> ``。无论条件真假, 消息表达式都会在检查期做完整类型与纯度检查。
4. 通过 `leave_isolated(..., "comptime assertions", lo, hi)` 拒绝任何 `!io`、声明效果、`with handle` 或 `use java`。
5. 模块顶层 `comptime assert` 可见本模块全部顶层 `const` 与纯函数 (无论声明先后), 因为求值阶段在所有 `const` 完成折叠后执行。
6. 未使用导入检查 (`import_use.dawn`) 遍历 `DComptimeAssert` 与 `SComptimeAssert` 的条件与消息表达式, 避免仅被编译期断言引用的导入被误判为未使用。

## 4. 编译期求值与诊断

复用 `selfhost/src/ir/interp.dawn` 的 `fold_expr` 与全套确定性预算 (`--comptime-fuel` 步数预算、嵌套深度、逻辑字节分配上限):
1. 求值顺序: `eval_module_in` 先折叠模块全部 `const`, 紧接着按声明顺序求值顶层 `tm.comptime_asserts`, 随后遍历 `tm.fns` 与 `tm.tests` 块内的 `TSComptimeAssert`。任何嵌套在条件或消息中的 `comptime { ... }` 块都会先折叠再供外层求值。
2. 条件为 `CVBool(true)`: 断言通过, 不产生任何诊断, 也不求值可选消息表达式 (惰性求值避免为通过的断言浪费燃料格式化字符串)。
3. 条件为 `CVBool(false)`:
   - 未提供消息时, 输出 `comptime: assertion failed: <源码条件文本>` (位于整个 `comptime assert(...)` 源码区间)。
   - 提供消息时, 用 `fold_expr` 求值 `<msg>` 得到 `CVStr(text)`, 输出 `comptime: assertion failed: <text>`。若 `<msg>` 自身求值失败 (如燃料耗尽或除零), 直接报告该求值诊断。
4. 求值期运行时故障 (除零、越界、显式 `panic`、燃料耗尽、禁用 builtin): 直接沿既有 `CtFailure` 路径报错, 完整保留内层优先的 `comptime call chain (innermost first)` 调用链, 绝不导致编译器或 LSP 崩溃。
5. 增量缓存与 LSP: 求值读取的跨模块常量与纯函数通过既有 `LowerCache.reads` 自动汇入 `CtOut.reads`, 下游依赖变更时 `incremental.dawn` 自动失效重算; `lspq.dawn` 遍历 `DComptimeAssert` 与 `SComptimeAssert`/`TSComptimeAssert`, 保证断言内部的悬停、跳转定义与实时诊断完整生效。

## 5. 零运行时字节保证

- 顶层 `DComptimeAssert` 仅保存在 `TModule.comptime_asserts`, 只供 `interp.eval_module_in` 消费, 不进入 `lower_module`、模块导出表 (`export_surface`)、JVM 类文件或 C 翻译单元。
- 块内 `TSComptimeAssert` 在 `selfhost/src/ir/lower.dawn` 的 `lower_stmt` 中直接降级为空语句列表 `[]`。
- 因此无论是在模块顶层还是函数体内部, 通过的 `comptime assert` 在 Core IR、JVM 字节码与原生 C 代码中均产生 **0 字节运行时开销**, 既不发射条件分支, 也不生成任何哑常量字段。

## 6. 不做的（理由）

- **不引入 `type` 形参、类型级算术或依赖类型**: `comptime assert` 严格停留于纯值级编译期布尔断言, 绝不把算术表达式或整数谓词引入 `Ty` 类型等价判定与泛型合一, 避免陷入复杂类型级求解器与后单态化错误泥潭。
- **不在本阶段引入函数级 `comptime` 形参 (`comptime k: Int`) 或 `comptime if` 分支折叠**: 这些属于后续 Tier 2 的值级特化工作; Tier 1 保持极小侵入度、零运行时代价并先打通顶层与块内静态断言基线。
- **不放宽 `assert` 关键字在普通运行期函数中的限制**: 运行期不变量仍使用显式 `panic(...)`, 测试断言仍限定在 `test` 块内的 `assert`, 与编译期零开销的 `comptime assert(...)` 语义边界清晰分离。
