# 轻量静态 Supertrait 蕴含约束设计

> 状态：**current**（2026-12-19 落地）

## 1. 背景与目标

Dawn 的 trait 系统此前只支持平面、彼此独立的单参数 trait（`trait Name[T]`），不支持在 trait 声明头标注父 trait 约束。在表达代数层次、容器协议或数值 dtype 协议（例如 `trait Ord[T]: Eq[T]`、`trait ScalarDtype[A]: HasDtype[A]`）时，每个消费方函数、条件 `impl` 和 trait 默认方法都必须重复手写整条祖先约束链（如 `[T: Eq + Ord]`），且语言无法在 `impl Sub[T]` 处静态强制要求 `Super[T]` 已经实现。

本文档定义 Dawn 的**轻量静态 Supertrait 蕴含约束**（static supertrait entailment）：

1. 允许在 trait 声明头声明一个或多个直接 supertrait，支持传递层次与菱形继承。
2. 保持 Dawn 的平面擦除字典传递（dictionary passing）编译模型与双后端统一 Core IR，**不改动 `runtime/c/dawn_rt.{h,c}` 与 `dawn_dict` 运行时布局**。
3. 在声明、实现、泛型约束、默认方法、关联类型/关联效果投影、`dawn fmt`、`dawn doc` 与 LSP 全链路提供一致的静态检验与诊断。

## 2. 表面语法与格式化

trait 声明在类型参数方括号 `]` 之后、`{` 之前支持可选的 supertrait 子句：

```dawn
trait Sub[T]: Super1[T] + Super2[T] {
  ...
}
```

带 capture 参数的 trait 可将自身 capture 参数转发给 supertrait：

```dawn
trait Sub[T: ^{c}, ^c]: Super[T, c] {
  ...
}
```

语法规则：

1. 冒号 `:` 后为以 `+` 分隔的非空 supertrait 应用列表；每项写成 `SuperName[T]` 或 `SuperName[T, cap_arg1, ...]`。
2. 每个 supertrait 应用的第一个实参必须是当前 trait 声明自身的类型参数名 `T`；若写成其他名字（如 `Super[U]`），在检查期报明确错误。
3. `trait Name[T: ^{c}, ^c]` 方括号内的冒号继续专用于 capture 上界；若误把 supertrait 写在方括号内（如 `trait Sub[T: Super]`），parser 明确提示将 supertrait 移至 `]` 之后（`trait Sub[T]: Super[T]`）。
4. `dawn fmt` 保持 `trait Sub[T]: Super1[T] + Super2[T] {` 单空格与幂等往返；没有 supertrait 的声明在 AST dump、`dawn fmt` 与 `dawn doc` JSON 输出中保持零字节变化。

## 3. 静态语义

### 3.1 声明注册与有向无环图（DAG）检验

模块内 `pass_register_traits` 采用三段式注册，支持模块内前向引用（`trait B[T]: A[T]` 可写在 `trait A[T]` 之前）：

1. **段 1（壳注册）**：先完成重名/prelude 冲突检查并分配每个局部 trait 的 `tid`、`tvar`、`scope_params`、关联类型与关联效果成员。
2. **段 2（supertrait 解析与环检测）**：在全部局部 trait 进入 `traits_by_name` 之后解析每个 trait 的 `supers`（验证目标 trait 存在、无重复直接 supertrait、subject 名称匹配、capture 实参数量与合约合法），随后对每个局部 trait 做 DFS 环检测。直接自环（`trait A[T]: A[T]`）与间接环（`A -> B -> C -> A`）均在检查期静态报错，并剥离成环边以保证后续错误恢复阶段不进入无限递归。
3. **段 3（方法注册）**：以 `[self] ++ supertrait_closure(self)` 作为当前 `T` 的约束集合注册每个 trait 的方法签名，使子 trait 方法签名可以直接投影祖先 trait 的关联类型（`T.Item`）与关联效果（`!T.E`），同时在默认方法体内自动拥有全部祖先 trait 字典。

### 3.2 传递闭包与确定性顺序

对任意 trait 应用 `app = Sub[args]`，定义 cycle-safe 传递闭包 `supertrait_closure(traits, app)`：

- 按源码声明顺序做确定性深度优先前序遍历，对每条边通过 `trait_contract.substitutions` 替换 capture 参数，首次出现去重。
- 例如 `D: B + C`、`B: A`、`C: A` 的严格祖先闭包恒为 `[B, A, C]`，完全不依赖哈希表迭代顺序。
- 若经由不同继承路径为同一祖先 trait 推导出互不相容的 capture 实参，在约束解析处报错。

### 3.3 泛型约束展开与投影

在 `resolve_bounds` 解析 `[T: B1 + B2]`（用于泛型函数与条件 `impl`）时，将每个显式约束展开为其自身加上传递祖先闭包并按首次出现去重，存入 `Sig.constraints` 与 `ImplI.constraints`：

- 在函数体与条件 `impl` 方法体内，调用祖先 trait 方法、将 `T` 传给仅要求 `[U: Super]` 的泛型函数、使用祖先 `Eq`/`Ord` 运算符以及投影祖先关联类型 `T.Item` 或关联效果 `!T.E`，全部自动成立，无需重复书写 `[T: Super + Sub]`。
- 若两个并列 supertrait 声明了同名关联类型或关联效果，既有 `resolve_assoc` / `resolve_eff_assoc` 歧义检测自动报出明确错误；同名 trait 方法继续受模块函数命名空间冲突规则约束。
- 面向用户的签名渲染（`sig_render`）会折叠已被同一参数更强约束蕴含的冗余祖先约束，避免把 `[T: Sub]` 渲染成冗长的 `[T: Sub + Super]`。

### 3.4 `impl` 完备性检验

在模块全部 `impl`（含 `derive` 生成的 `impl`）注册入 `impl_table` 之后，对每个带 supertrait 的局部 `impl` 校验其传递闭包中的每一个祖先 trait 应用：

- 在 `impl` 自身的类型参数、展开后的 `constraints` 与 `scope_params` 环境下，复用标准 witness 解析器验证每个祖先 trait 对 `subject` 可解。
- 同模块内 `impl Sub[Point]` 可写在 `impl Super[Point]` 之前，因为校验在全模块注册完成后统一执行。
- 混凝土 `impl`、条件 `impl`（如 `impl[T: Sub] Sub[Box[T]]` 依赖 `impl[T: Super] Super[Box[T]]`）、结构化默认 `Eq`/`Hash`、`derive Ord`/`Show` 与 opaque 继承规则均自动一致生效。

### 3.5 导出面可见性检验

`pass_export_surface` 中的 `surface_trait` 检验公开 trait 的所有直接 supertrait 必须对相同受众可见；`pub trait Sub[T]: PrivateSuper[T]` 被静态拒绝，防止私有 trait 经 supertrait 约束泄漏到公开契约。

## 4. Core IR Lowering 与双后端零运行时变更

Dawn 的字典传递模型为每个函数参数约束传递平面擦除字典参数。借助第 3.3 节的闭包展开，大多数调用点与后端路径无需任何新运行时结构：

1. **泛型函数与条件 `impl`**：`bind_dicts` 与调用点 witness 解析按展开后的 `Sig.constraints` / `ImplI.constraints` 传递平面字典列表 `[dict_Sub, dict_Super1, ...]`，JVM 字节码与 Native C 代码生成直接复用既有平面参数机制。
2. **带 supertrait 的 trait 默认方法**：
   - 无 supertrait 的 trait（`len(tr.supers) == 0`）继续使用 `CSlotDefault` 与单字典 `CDefault`，所有既有 trait 的 Core IR、JVM 字节码与 C 输出保持 0 字节差异。
   - 带 supertrait 的 trait，其默认方法 `CDefault` 接受 `[dict_Sub, dict_Super1, ...]`（共 `1 + |closure|` 个平面字典参数）。直接静态调用（`WConcrete` 且未覆写）经 `witness_values(st, ws)` 直接传入全部字典；经 `CMethod` 动态分发时，`dict_slot` 为未覆写的默认方法生成与 `make_bridge` 同形的轻量单字典桥接函数 `make_default_bridge`（`CSlotFn`），从既有 `dict_Sub` 的 `CDictArg` 或静态常量 `CDictRef` 组装祖先字典并转调 `CDefault`。
   - JVM 端 `gen_dict_class` 对字典槽统一使用单字典槽描述符 `trait_slot_desc`（1 个字典参数 `this`），而 `CDefault` 本体继续使用多字典 `fn_desc_with_dicts`。
   - Native 端 `c/rc.dawn`、`c/emitc.dawn` 与 `runtime/c/dawn_rt.{h,c}` 均无需任何修改，`dawn_dict` 内存布局保持零变更。

## 5. 文档与 LSP 集成

1. `dawn doc` 在 trait JSON 对象中仅当 `len(td.supers) > 0` 时输出 `supertraits` 字段，保证既有无 supertrait 的文档 JSON 零字节差异。
2. LSP（`lsptok`、`lspq`、`lspc`、`lspdot`）在 trait 头部的 supertrait 名字处提供接口语义高亮、悬停签名与跳转定义，并在 trait 头部渲染完整 supertrait 子句；因为 `current_tparam_bounds` 与 `Sig.constraints` 包含展开后的祖先约束，点补全与悬停自然支持祖先方法与关联成员。

## 6. 不做的（理由）

1. **不做动态字典向上转型（dynamic trait upcasting）与嵌套 vtable**：Dawn 没有 trait object 动态分发类型，所有多态均为静态编译期单态化或字典传递。引入父字典内嵌指针会改变 `dawn_dict` 与 JVM 接口层次，增加间接寻址与运行时耦合，而在平面字典传递下编译期展开闭包即可零运行时成本满足全部静态蕴含需求。
2. **不做多参数 trait（multi-parameter type classes）**：Dawn 的 coherence 与孤儿规则建立在单参数主类型构造器头部索引（`(trait_id, Head)`）之上；多参数 trait 会破坏唯一匹配与终止性保证，不属于本次轻量正交补齐范围。
3. **不在本阶段改动 `std/` 或 prelude trait 层次（例如把 `Ord` 改为 `trait Ord[T]: Eq[T]`）**：当前 `v0.107.0` 种子编译器尚未识别 supertrait 语法，且 `selfhost/` 必须能由当前种子编译；将 `Ord: Eq` 或 `ScalarDtype: HasDtype` 等标准库/包层次迁移留待发布包含本特性的新种子之后再独立评估。
