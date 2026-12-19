# 结构化积协议 (`derive Product`) 与条件 `impl` 关联类型投影设计

> 状态: **current**。对应实现: `selfhost/src/check/{types,passes,checker}.dawn`、`selfhost/src/ir/lower.dawn`、`selfhost/src/main.dawn`、`selfhost/src/doc.dawn`。

## 1. 动机与问题背景

Dawn 是单参数名义式 typeclass + 擦除字典传递语言, 明确不支持变参泛型、高阶类型 (HKT) 与过程宏 (`docs/spec.md`)。随着 GPU 算子家族 (`std/gpu` + `packages/tileir`) 推进至需要 7 至 13 个异构内核参数的算子 (如 LayerNorm 双输出、FA2 反向、Fused AdamW、Mamba-2 SSD、per-block FP8 注意力), 固定元数包装 `Entry1..Entry6` / `trace1..trace6` / `launch_entry1..launch_entry6` 形成了结构性参数悬崖; 同时 `packages/json`、`packages/sqlite` 等通用库也长期缺乏零样板的结构化记录遍历手段。

编译器不认识 GPU 或 JSON (`docs/spec.md`), 因此正确的语言层底座必须是完全**领域中立**的最小结构化积协议:

1. **在 prelude 提供极简异构积链表 `HNil` 与 `HCons[H, T]` 以及可派生 trait `Product[R]`**。
2. **放宽条件 `impl` 关联类型右侧的投影限制 (`docs/spec.md` §3.5 关联类型条款)**, 允许 `impl[T: Tr] ... { type Out = T.Out }` 及 `type Out = HCons[H.Out, T.Out]` 在严格结构递减前提下递归计算映射类型。

## 2. 为什么选 `derive Product` 而不是 `Entry7/8` 或变参泛型/过程宏

- **为什么拒绝变参泛型与 Zig 式 `comptime` 反射**: 变参泛型需要改造统一算法、字典传递 ABI 与 Core IR 参数包展开; `comptime` 类型反射把 `type` 放进编译期求值域并要求全量单态化, 与 Dawn 的擦除字典传递与增量 LSP 架构直接冲突。
- **为什么拒绝 HKT 并如何绕过无 HKT 困境**: 引入 HKT 会大幅抬高类型检查与推断复杂度。结合 `derive Product` + 条件 `impl` 关联类型投影后, 宿主发射侧直接把任意字段数的具名 Record 映射为扁平 `HCons[Launch[D1], HCons[..., HNil]]` 并经 `field_names(args)` 做参数名校验; 设备录制侧可配合类型累加构建器 (`KernelBuilder[P]`) 产出 `Entry[P]`, 无需 HKT 也不必为每个核手写三份 Record。
- **为什么放入 prelude 而非单独 `std` 模块**: `derive Product` 由编译器在 `passes.dawn` 合成 `impl` 并在 `lower.dawn` 降级为标准 Core IR, 与 `derive Ord` / `derive Show` 同轨。把 `HNil`、`HCons` 与 `Product` 放在 prelude 可让任何模块零 `use` 直接书写 `derive Product`, 避免与 `std` 模块产生循环依赖。

## 3. Prelude 类型与 `Product` 协议契约

### 3.1 `HNil` 与 `HCons[H, T]`

- `HNil` (`HNIL_ID = 3`): 单无参构造器单元类型 (`is_record = false`, 构造器 `HNil`), 构造与模式匹配均直接写作 `HNil`, 自带结构化 `Eq`/`Hash` 与 prelude `Ord`/`Show` impl。
- `HCons[H, T]` (`HCONS_ID = 4`): 双泛型参数具名记录 (`is_record = true`, 字段 `head: H, tail: T`), 支持 `HCons { head = h, tail = t }` 构造、`x.head`/`x.tail` 字段读取与模式解构, 自带结构化 `Eq`/`Hash` 与条件 prelude `Ord`/`Show` impl (`impl[H: Show, T: Show] Show[HCons[H, T]]`、`impl[H: Ord, T: Ord] Ord[HCons[H, T]]`)。
- `HNil` 与 `HCons` 受 prelude 类型重定义保护, 与 `Option`/`Result`/`ForeignError` 一致。

### 3.2 `trait Product[R]`

```dawn
trait Product[R] {
  type Repr
  fn to_product(r: R) -> R.Repr
  fn from_product(repr: R.Repr) -> R
  fn field_names(r: R) -> List[String]
}
```

关键设计取舍:

1. **为什么 `field_names(r: R)` 接收 `r: R` 而不是 0 参 `field_names()`**: Dawn 没有调用点显式类型参数 (`docs/spec.md` §3.5: 类型参数必须从实参或期望返回类型推断)。0 参且返回 `List[String]` 的方法在 `R` 未出现在参数或返回值时永远无法推断 `R`。按规范对 `Iter` 等 trait 的一贯做法, 将主体 `r: R` 放在第 0 位后, `field_names(r)` 与点调用 `r.field_names()` 在具体与泛型上下文中均可零标注调用。
2. **为什么 `from_product(repr: R.Repr) -> R` 可直接推断 `R`**: `checker.dawn` 的 `check_call` 在检查实参之前先经 `seed_from_expected` 用期望返回类型播种类型参数, 因此 `let p: Point = from_product(h)`、`assert p == from_product(to_product(p))` (因 `==` 用左侧类型播种右侧期望) 与泛型返回位 `fn rt[R: Product](r: R) -> R = from_product(to_product(r))` 均可立即绑定 `R` 并急切归约 `R.Repr`。
3. **为什么 `Product` 为闭合 `^{}` trait**: 数据记录 (`Launch`、JSON DTO、SQL 行模型等) 均为无局部 `Scope` 捕获的闭合值类型, 保持闭合可让泛型签名直接书写 `[R: Product]` 而无需携带 `Product[^{}]` 噪声。
4. **方法名注入**: `to_product`、`from_product`、`field_names` 随 prelude 注入函数命名空间, 可被模块内局部声明遮蔽 (同 `cmp`/`show`/`len`)。

### 3.3 `derive Product` 合成与边界拒收规则

`types.derivable_traits()` 封闭表扩为三项: `Ord, Show, Product`。

- **支持范围**: 任意单构造器记录 (`record`), 包含单字段、多字段 (含 8 至 12+ 字段) 以及泛型记录 (`type Pair[A, B] = { a: A, b: B } derive Product`); Dawn 语法要求记录至少声明一个字段, 空异构列表终结符由 `HNil` 表示。
- **零字段 trait 约束**: 与 `derive Ord`/`Show` 不同, `derive Product` 对泛型记录合成 `impl[A, B] Product[Pair[A, B]]` 时**不**附加 `A: Product` / `B: Product` 约束, 也不要求记录字段类型实现 `Product` (`to_product`/`from_product` 仅按字段拆装顶层记录)。
- **边界拒收**:
  1. **非记录类型 (`enum` / 多构造器或位置和类型)**: 在 `pass_type_shells` 精准报错 `cannot derive Product for <Name>: Product can only be derived for record types`, 不静默退化。
  2. **携带局部 `Scope` 捕获的记录**: 在 `check_derived_fields` 校验记录字段捕获为空, 拒收含局部 `Scope` 的记录派生闭合 `Product`。
  3. **跨模块与不透明包装 (`opaque type`)**: 不透明类型仅继承 `Eq`/`Hash`/`Ord`, 绝不继承底层记录的 `Product` impl, 保证跨模块封装边界不被 `derive Product` 穿透; `pub` 记录的字段类型可见性继续由既有隐私泄漏检查守护。
- **零后端特化**: `lower.dawn` 在 `prim_relation` 中按方法名直接将 `to_product`、`from_product`、`field_names` 降级为标准 Core IR (`CCtor`、`CField`、`CBlock`、`CListLit`), JVM 字节码、Native C (含 Perceus RC 与 ASan/LSan) 及 `comptime` 解释器自动复用同一份 Core, 无需任何后端特判。

## 4. 放宽条件 `impl` 关联类型投影与终止性守卫

此前 `passes.dawn` 禁止 `impl` 中的 `type M = X` 将 `X` 直接绑定为关联类型投影 (`an associated type binding cannot be a projection`), 挡住了 `impl[T: Wrap] Wrap[Box[T]] { type Inner = T.Inner }` 与基于 `HCons[H, T]` 的递归映射 (`type Out = HCons[H.Out, T.Out]`)。

放宽后的规则与双层终止性保障:

1. **合法性条件 (`passes.dawn`)**: 允许条件 `impl` 的 `type M = X` 在顶层或类型构造器内部包含关联类型投影 `Ti.Member`, 前提是每一处投影的主体 `Ti` 必须是该 `impl` 自身声明的类型参数 (由 `resolve_assoc` 校验作用域与唯一 bound 归属, 且由 `impl` 主体头规则保证 `Ti` 是 `C[T1, ..., Tk]` 的严格真子项)。
2. **结构递减终止证明**: Dawn 禁止对裸类型参数写 blanket impl (`impl[T: A] A[T]`), 禁止具体类型投影 (`Box[T].Out`), 也禁止链式投影 (`T.A.B`)。因此每一步归约把 `C[a1, ..., ak].M` 替换为仅含 `ai.Mi` 的类型, 每次展开参数类型树高严格递减, 必然在有限步内停机。
3. **防御性环路与深度守卫 (`checker.dawn`)**: `reduce_assoc` 升级为带活动集合 `active: List[(String, Int, String)]` 与深度上限 (`64`) 的 `reduce_assoc_in`, 即使未来或白盒测试构造出循环 `ImplI` 绑定图, 也会在检测到重复 `(ty_key(s), tid, name)` 或超深时立即停机返回未归约节点, 杜绝无限递归与栈溢出。

## 5. 不做的 (理由)

- **不在本刀修改 `std/gpu.dawn`、`packages/tileir/`、`packages/json/` 或 `packages/sqlite/`**: 按分刀与目录隔离策略, 本刀专注语言与编译器底座 (`derive Product` + 关联类型投影); `std/gpu` 统一 `Entry[P]` 与业务包接入在后续独立 PR 完成, 保持本刀对 GPU 摘要零扰动。
- **不引入高阶类型 (HKT)、变参泛型、过程宏或类型级 `field_names` 幻影代理**: 保持语言核心小而纯, 避免为极少数场景引入复杂类型机制。
- **不对 `enum` (和类型 `Sum` / `Coproduct`) 做 `derive Sum`**: 当前生产痛点全部集中在异构记录参数包与结构化行/对象映射, 和类型泛型协议待真实需求出现后再单独评估。
- **不在本刀放宽条件 `impl` 的关联效果转发 (`effect E = !T.E`)**: 关联效果转发涉及证据参数槽位布局与运行期字典构造协议, 与本次类型级投影归约正交, 留待独立设计。
