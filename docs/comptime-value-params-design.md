# 纯值级 `comptime` 函数形参与 `comptime if` 设计

> 状态：current

## 1. 背景与动机

Tier 1（[comptime-assert-design.md](comptime-assert-design.md)）已提供零运行时字节的模块顶层与块内 `comptime assert`，但它只能校验固定常量，无法把不变量参数化到函数签名上。实际工程中（如 GPU 内核瓦片尺寸 `hq % hkv == 0`、`is_pow2(bm)`、`sm_arch >= 100` 架构分支裁剪，以及定长二进制协议头尺寸校验），调用方希望在函数声明处声明编译期常量形参，在 `dawn check` 阶段即按每个调用点的常量实参完成断言验证、死分支裁剪与无冗余特化。

本设计实现纯值级 `comptime` 函数形参（`fn f(comptime k: Int, x: Float) -> Float`）与编译期条件分支（`comptime if cond { a } else { b }`），同时严守以下架构红线：
1. **绝不修改 `Ty` 枚举**：不做依赖类型、不做类型级算术（不做 `[T; N]`）、不修改 `TyFn` 或 `unify`。编译期参数信息仅记录在 `Sig.comptime_params: List[Int]` 中（与 `Sig.caller_params` 并列）。
2. **仅接受纯常量值**：禁止 `comptime T: type`，禁止泛型类型变量 `fn f[T](comptime x: T)`，禁止闭包、自定义与标准库 `opaque` 资源句柄（如 `TcpStream`、`Child`、`Cursor`）、`Map`/`Set`/`Array` 及 `Mem[@s]`；支持 `Int`/`Float`/`Bool`/`Char`/`String`/`Bytes`/`Unit` 以及仅由它们组成的 `List`/元组/record/ADT。
3. **禁止一等函数值逃逸**：带 `comptime` 形参的函数不能作为普通运行时函数值传递或存入集合（`let g = f`、`map(xs, f)`、`[f]` 均直接报错并提示使用闭包包装固定编译期实参）。
4. **定义处完整类型检查**：函数体（包含 `comptime if` 两个分支）在定义模块即完成完整类型检查，避免 Zig 鸭子类型导致的未实例化体静默带错与 IDE 补全退化。

## 2. 语法与格式化

复用既有 `comptime` 关键字，不新增任何保留字：

```dawn
fn is_pow2(n: Int) -> Bool = n > 0 && (n & (n - 1)) == 0

pub fn gqa_flash_attn_kernel(
  comptime hq: Int,
  comptime hkv: Int,
  comptime bm: Int,
  comptime bn: Int,
  comptime sm_arch: Int,
  q: Int,
) -> Int = {
  comptime assert(hq > 0 && hkv > 0 && hq % hkv == 0,
    "GQA requires hq to be a positive multiple of hkv")
  comptime assert(is_pow2(bm) && bm >= 32 && bm <= 128,
    "block_m must be a power of two in [32, 128]")
  let group_size = hq / hkv
  let pv_promote = comptime if sm_arch >= 100 { false } else { true }
  if pv_promote { q + group_size + bm + bn } else { q + group_size * bm + bn }
}
```

语法与位置边界：
- 仅顶层 `fn` 声明的参数允许前置 `comptime` 修饰，可出现在任意参数位置并支持常量默认值（如 `comptime align: Int = 16`）。
- 明确拒绝 `comptime T: type`（提示改用泛型 `fn f[T](...)`）。
- 明确拒绝在 `trait` 方法、`impl` 方法、`effect` 操作、局部 `fn` 与匿名 lambda 参数上使用 `comptime`。
- `comptime if cond { ... } [else if ... | else comptime if ... | else { ... }]` 在主表达式位置以 `COMPTIME` 接 `IF` 消歧，与 `comptime { ... }` 与 `comptime assert(...)` 无冲突。无 `else` 时分支须为 `Unit` 且不吞并后续括号调用。
- `front/fmt.dawn` 保持 `comptime p: T`、`comptime if`、`else comptime if` 往返幂等格式化。

## 3. 类型检查与签名合同

1. **参数类型校验（`check/passes.dawn`、`check/cx.dawn`）**：`is_comptime_param_type` 校验每个 `comptime` 形参类型必须为具体纯常量值类型（`Int`/`Float`/`Bool`/`Char`/`String`/`Bytes`/`Unit` 及仅由它们组成的 `List`/元组/record/ADT），拒绝泛型 `TyVar`/`TyAssoc`、`TyFn`、非 `Char` 的 `TyOpaque`（如 `TcpStream`）、`Map`/`Set`/`Array` 等。`Sig.comptime_params` 纳入 `Eq[Sig]`、`Hash[Sig]` 与 `sig_render`。
2. **函数体内作用域（`check/checker.dawn`）**：`Frame.comptime_locals` 记录当前顶层函数的 `comptime` 参数符号表。`enter_isolated_comptime` 用于检查函数体内的 `comptime assert`、`comptime if` 条件、`comptime { ... }` 以及嵌套调用的 `comptime` 实参，仅暴露外层 `comptime` 形参，彻底隔离运行时局部变量、可变绑定与任何效果（`!io` 或声明效果）。
3. **调用点常量性检查**：`check_comptime_call_arg` 在隔离纯帧中检查每个 `comptime` 实参；若引用了外层运行时变量，精准报 `comptime argument for \`k\` must be a compile-time constant, but \`x\` is a runtime variable`。命名参数重排或省略默认值时，`arrange_call_args` 保持 `comptime` 实参内联而不溢出到运行时 `let` 临时变量，保证副作用求值顺序与编译期折叠互不干扰。
4. **函数值逃逸与 `extern` 拒绝**：`fn_value` 直接拒绝 `len(f.comptime_params) > 0`，并给出 `(x) => f(..., x)` 包装提示；`extern c` 顶层函数禁止声明 `comptime` 形参。

## 4. 求值、特化与零后端改动降级

1. **调用点求值与去重（`ir/interp.dawn`、`ir/specialize.dawn`）**：
   - 未实例化的带 `comptime` 形参模板函数在定义模块仅立即求值不依赖 `comptime` 形参且不在 `comptime if` 保护下的无条件 `comptime assert` / `comptime { ... }`；依赖 `comptime` 形参的断言与分支延迟到具体调用点求值。
   - 每个调用点按当前环境折叠所有 `comptime` 实参为 `List[ConstValue]`，经带类型标签、长度前缀与 IEEE-754 浮点位模式的规范编码计算 SHA-256 前 16 位十六进制，构造确定性特化名 `callee$ct$<hash16>`。
   - 相同 `(callee_owner, spec_name)` 仅特化一次并复用；带相同常量实参的自递归立即收敛并复用同一特化体；变化常量实参的递归受 `MAX_SPEC_DEPTH = 32` 与单模块 `MAX_SPECS_PER_MOD = 512` 保护，超限报确定性编译错误，绝不栈溢出或 OOM。
   - 失败的特化缓存诊断并在同一模块后续相同非法调用点复放；同模块 `comptime assert` 失败发射双锚点诊断（主 span 指向调用点，`note:` 指向被调函数内的断言位置并附 `in \`callee\` with comptime p1 = v1, ...`）；跨模块失败在调用点 `hint:` 中完整标明被调模块、函数名与展开后的编译期实参。
   - `comptime if` 求值条件后仅遍历命中的一侧分支；死分支内的 `comptime assert(false)` 与嵌套特化调用均不触发。
2. **整程序特化降级（`driver/analyze.dawn:specialize_program`、`ir/specialize.dawn`）**：
   - 在 `main.dawn`、`c/cdriver.dawn` 与双端 `__lower` 降级之前统一执行：丢弃所有带 `comptime` 形参的原始模板函数，在声明模块原地追加去重后的运行时专用 `TFun`（剥离 `comptime` 形参并移位 `caller_params`，把对 `comptime` 形参的读取替换为常量字面量或合成 `XComptime` 并从闭包 `captures` 中移除，彻底擦除 `TSComptimeAssert` 与 `XComptimeIf` 死分支），并将所有调用点重写为指向 `callee$ct$<hash16>` 的普通运行时调用。
   - 由于特化体落回声明模块，`callee` 内部调用私有辅助函数或读取私有 `const` 在 JVM 与 C 后端均天然合法；JVM 后端（`jvm/emit.dawn`）与 C 后端（`c/emitc.dawn`、`c/rc.dawn`、`c/infer.dawn`）及 Core IR 节点集合零改动，未用该特性的程序零开销、零 `Emit-Change`。

## 5. LSP 与增量缓存

- 跨模块特化时，`specialize_call` 将被调模块路径记入调用方 `CtOut.reads`。编辑无关模块时调用方 100% 命中 `driver/incremental.dawn` 缓存；编辑被调模块的断言体（即使导出签名未变）立即失效调用方并刷新诊断红线。
- `lspq.dawn` 遍历 `EComptimeIf` 两分支，保证死分支内的跳转定义、悬停与未用导入分析准确；`sig_render` 显示 `comptime p: T`；`lspdot.dawn` 同步移位 `comptime_params`；`lspeval.dawn` 安全跳过对特化调用的悬停求值，同时保留对常量实参的折叠预览。

## 6. 他山对照与教训

- **Zig `comptime`**：借鉴其按调用点常量单态化、编译期分支裁剪与零运行时开销；规避其把 `type` 做成一等 `comptime` 值引发的鸭子类型延迟报错与 IDE 补全困难，Dawn 坚持定义处全量类型检查与禁止 `comptime T: type`。
- **Mojo `@parameter`**：借鉴编译期参数与运行时参数的清晰分离及 GPU 瓦片/架构特化模型；规避将参数表达式放入类型相等判定带来的依赖类型复杂度，Dawn 将其严格留在 `Sig` 而非 `Ty`。
- **Rust `generic_const_exprs` / `min_generic_const_args`**：汲取将任意常量算术引入类型合一导致不可判定与多年技术债的反面教训，Dawn 从原点切断 `comptime` 值进入 `Ty` 的路径。

## 7. 不做的（理由）

- **不做 `comptime T: type` 或返回类型的编译期函数**：Dawn 已有参数多态泛型与 trait 约束，允许 `comptime` 计算类型会破坏定义处独立类型检查、LSP 补全速度与模块单向依赖边界。
- **不把 `comptime` 值放进 `Ty`（不做 `[T; N]` 依赖数组类型）**：避免将类型合一升级为任意算术等价判定问题；张量与协议尺寸约束由 `comptime assert` 与运行时只读元数据承担。
- **不在 v1 支持 `trait` / `impl` / `effect` 操作上的 `comptime` 形参**：动态字典与 effect evidence 为运行时值，无法在编译期按调用点静态单态化。
- **不做局部函数与匿名闭包的 `comptime` 形参**：局部闭包是一等运行时值，与禁止函数值逃逸红线冲突。
