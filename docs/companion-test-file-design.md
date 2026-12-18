# 伴生测试文件设计

> 状态：**current**。2026-12-18 对应 issue #1127 按四刀完成落地与规范同步（刀 1 加载与只读子 `Cx` 检查，
> 刀 2 `<mod_path>$test` 降级与 JVM/native 双端 `dawn test`，刀 3 LSP 跨文件导航、重命名与 `comp_memo` M9 缓存失效，
> 刀 4 `spec.md`/`spec.en.md` 规范同步与常驻回归语料接入）；权威语言规则已合入 [docs/spec.md](spec.md) §3.4、§10.1 与 §10.5。

## 一、问题与现状基线

按现行规范（[docs/spec.md](spec.md) §3.4），`test` 块必须写在被测模块文件内部，才能访问该模块的私有声明。
当项目希望保持生产源文件干净、把白盒测试代码移出生产文件时，Dawn 目前没有官方支持的布局。
实际生产项目（如 `dawnop-site`）为此维护了 341 行的拼接脚本 `backend-dawn/scripts/test_project.py`，在测试前把独立测试片段拼进每个模块的临时副本并反算诊断行号。

文本拼接会触发两类结构性故障：

1. **导入表污染生产代码**：规范 §10.3 规定整模块导入别名与局部变量共享同一命名空间。测试片段引入 `use std/bytes` 后，会与生产函数里原本无关的局部变量 `let bytes = ...` 冲突（`shadows the imported module`），且错误落在从未改过的生产代码行上。
2. **源码位置失真与构建耦合**：反算行号对编辑、诊断与 LSP 全部不可见；若改把测试辅助函数与 `use` 直接留在生产文件中，测试专用辅助函数会作为用户模块函数进入 `reach.dawn` 的根集合并被编进产物。

下表固定到设计起草时的基线提交 `7ba8dfa41`，记录改造前的**历史起点**与演进依据；四刀实现已将后文合同全部落地。

| 依据 | 当前规范与 selfhost 实现 |
|---|---|
| B1 行内测试 | `test "..." { ... }` 与 `test decl`（文档示例）位于模块文件内，共享模块私有可见性；`dawn build` 剥除 `test` 块体，但不剥除顶层测试辅助函数。[spec.md §3.4](spec.md)（749 至 791 行）。 |
| B2 模块路径约束 | 模块路径的每一段必须匹配 `[a-z_][a-z0-9_]*`，不含 `.` 或 `-`；`bad_segments` 拒绝其余文件名。`foo.test.dawn` 在词法与路径规则上绝不可能与任何合法模块路径冲突。[spec.md §10.1](spec.md)（3472 至 3476 行）；`selfhost/src/driver/analyze.dawn`（118 至 135 行）。 |
| B3 目录与文件加载 | `walk_tree` 递归收集所有 `.dawn` 文件；目录模式 `load_directory_planned` 加载 `src/` 下全部模块，文件模式沿 `use` 闭包加载；native 驱动拒绝 `--closure`，不支持对目录构建收窄闭包。`selfhost/src/driver/analyze.dawn`（242 至 263、354 至 388 行）；`selfhost/src/nmain.dawn`（292 行）。 |
| B4 三档可见性 | 可见性固定为模块私有、`pub(pkg)` 与 `pub` 三档；设计期已明确拒绝测试友元打洞。把模块私有辅助函数全量放宽为 `pub(pkg)` 会破坏模块封装边界。[spec.md §10.4](spec.md)（3583 至 3606 行）；[package-visibility-design.md](package-visibility-design.md) §二。 |
| B5 导入与名称遮蔽 | 整模块导入别名与本模块顶层声明、参数、局部变量同命名空间；未使用的导入在模块无其他诊断时报错（`unused import`）。[spec.md §10.2 与 §10.3](spec.md)（3527 至 3581 行）；`selfhost/src/check/passes.dawn`（4080 行）。 |
| B6 检查管线与不透明类型 | `check_module` 依次执行 `check_module_headers`（含 `pass_java_uses`、`pass_imports`、类型/效果/trait/impl/签名注册与 `pass_export_surface`）与 `check_module_bodies`；`sees_through(cx, owner)` 按 `cx.owner_class` 决定是否透视本模块 `opaque type`。`selfhost/src/check/checker.dawn`（1050、17035 至 17141 行）；`selfhost/src/check/cx.dawn`（185 至 406 行）。 |
| B7 产物可达性与构建清单 | `reach.dawn` 将每个用户模块的全部函数视为根；`analyze.root_sources` 收集根包全部已加载源码供 `buildinfo` 计算位置无关摘要。`selfhost/src/ir/reach.dawn`（21、649 至 665 行）；`selfhost/src/driver/analyze.dawn`（293 至 302 行）。 |
| B8 格式化与 LSP | `dawn fmt` 对目录与文件按 `.dawn` 后缀遍历；LSP 经 `uri_to_path` / `path_to_uri` 与工作区模块步骤缓存维护诊断与查询。`selfhost/src/nmain.dawn`（1320 至 1370 行）；`selfhost/src/lsp/server.dawn`（233、416、755 行）。 |

## 二、外部语言先例与方案取舍

外部资料核查于 2026-12-17；以下先例用于说明方案取舍，不是 Dawn 的现行规则。

| 语言 | 白盒测试组织方式 | 导入隔离 | 产物排除方式 | 可见性代价与对 Dawn 的启示 |
|---|---|---|---|---|
| **Rust** | 同文件 `#[cfg(test)] mod tests { use super::*; }` 或外部子模块 `foo/tests.rs`；另设顶层 `tests/` 作黑盒测试 | 有（独立子模块，导入不污染父模块） | `#[cfg(test)]` 条件编译整块剥除 | 零可见性打洞，但依赖条件编译与嵌套模块树；Dawn 无嵌套模块，取其「只读访问父模块私有项 + 独立导入」语义。[Rust Book 11.3](https://doc.rust-lang.org/book/ch11-03-test-organization.html) |
| **Go** | 同目录 `foo_test.go`：写 `package foo` 为白盒，写 `package foo_test` 为黑盒 | 有（`import` 为文件级作用域） | `go build` 固定忽略 `*_test.go`，无需清单配置 | 零新关键字、零 manifest 配置；Dawn 以 `.test.dawn` 替代 `_test.dawn` 以避开合法模块名冲突。[Go testing](https://pkg.go.dev/testing) |
| **Gleam** | 仅顶层 `test/` 黑盒目录；内部函数借 `@internal pub` 暴露给同包并隐藏文档 | 有（独立模块） | 构建与测试分离目录根 | 强制放弃真正模块私有函数的白盒单测，且 `@internal` 非强可见性，与 B4 相悖。[Gleam Tour](https://tour.gleam.run/) |
| **Java** | 镜像目录 `src/test/java` 同包名，只见 `package-private` 与 `public`，不见 `private` | 有（独立编译单元） | 构建工具分源码集 | 无法白盒测试 `private`，常迫使作者放宽封装。[JUnit 5 Guide](https://junit.org/junit5/docs/current/user-guide/) |
| **Swift** | 独立测试 target 配合 `@testable import Mod` 放开 `internal`，仍不见 `private` | 有（独立 target） | 仅 `-enable-testing` 生效 | 新增专有导入修饰符却仍解决不了私有单测，增加可见性特例。[Swift Access Control](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/accesscontrol/) |
| **Zig** | 行内 `test` 与 `decltest`，同文件可见私有项 | 无（共享顶层 `const` 导入，须在测试块内局部 `@import`） | 惰性语义分析 | 概念最简，已由 B1 采纳；大型模块仍需文件级拆分出口。[Zig Test](https://ziglang.org/documentation/master/#Zig-Test) |

**推荐方案：采用同级伴生测试文件 `foo.test.dawn`。**

理由是语言纯洁与最小概念集：复用 B2 的合法模块路径约束（合法模块名绝不含 `.`），无需新增任何关键字、新语法、新可见性档位或 `dawn.toml` 配置段；吸收 Go `*_test.go` 的文件级导入隔离与零配置产物排除，同时避免 Rust 式条件编译与嵌套模块复杂性。拒绝 `[test] roots` 友元与 `@testable` 的详细理由见第七节。

## 三、核心不变量

拟议合同收束为六条不变量，确保前端、检查器、后端与 LSP 只有一套统一语义。

### 3.1 命名与一对一伴生不变量

- 任何形如 `<dir>/<name>.test.dawn` 的文件均为同目录 `<dir>/<name>.dawn` 的**伴生测试文件**，其中 `<name>` 必须匹配合法模块段 `[a-z_][a-z0-9_]*`。
- 因为 `<name>.test` 含有 `.`，它永远不是独立模块，任何文件均不得编写 `use .../name.test`（沿用既有语法与模块路径错误）。
- **孤儿即错误**：当存在 `<dir>/<name>.test.dawn` 而同目录不存在 `<dir>/<name>.dawn` 时，`dawn check`、`dawn test` 与 LSP 直接报错，提示主模块缺失或已重命名；绝不静默忽略或降级为黑盒模块。
- **非法多段后缀拒绝**：如 `foo.a.test.dawn` 或 `.test.dawn`（主干 `<name>` 不满足 `[a-z_][a-z0-9_]*`）直接报非法文件名错误，防止一对多伴生或无名伴生文件出现。
- **与行内测试并存**：主模块 `foo.dawn` 内原有的行内 `test "..." { ... }` 与 `test decl` 继续完全有效。模块作者可按体量自由选择行内测试、伴生测试文件或两者混用。

### 3.2 单向作用域扩展与隔离导入表

- **主模块零感知**：`foo.dawn` 的解析、类型检查、`Cx`、`ModExports`、Core IR、C/JVM 代码生成与 `buildinfo` 完全不感知 `foo.test.dawn` 的存在。同一份 `foo.dawn` 在存在或删除 `foo.test.dawn` 时，生产检查结果与构建产物逐字节一致。
- **独立解析与真实位置**：`foo.test.dawn` 按自身文件路径与字节偏移独立词法解析，所有诊断与断言位置直接指向 `foo.test.dawn` 的真实行号与列号，无需任何文本拼接或行号映射。
- **只读子 `Cx` 检查**：在 `foo.dawn` 检查完成后，编译器从其后置 `Cx` 构造伴生检查上下文：
  - **继承主模块声明表**：可直接引用 `foo.dawn` 自身声明的所有顶层项（私有、`pub(pkg)`、`pub` 的 `fn`、`type`、`opaque type`、构造器、`alias`、`const`、`trait`、`effect`）以及当前全局 `impl_table` 和 `prelude`。
  - **继承不透明类型透视权**：保留主模块的 `owner_class` 身份用于 `sees_through(cx, owner)` 判定，因此 `foo.test.dawn` 可以像 `foo.dawn` 一样构造、解构与检查 `foo.dawn` 自己声明的 `opaque type` 底层表示；对其他模块的 `opaque type` 仍严格保持不透明。
  - **彻底隔离导入表**：清空主模块的 `module_aliases`、`module_exports`、`module_fn_sigs`、`imported_names`、`selective_exports`、`import_renames` 与 `java_classes`，仅按 `foo.test.dawn` 自身的 `use` 与 `use java` 重新执行导入解析。
  - **绝不回流**：`foo.test.dawn` 的导入别名、选择性导入与顶层私有声明绝不写回 `foo.dawn` 的 `Cx` 或 `ModExports`。`foo.test.dawn` 中的 `use std/bytes` 与 `foo.dawn` 中的 `let bytes = ...` 完全隔离。
  - **局部命名冲突归责在伴生文件**：若 `foo.test.dawn` 中的导入别名或伴生顶层声明与 `foo.dawn` 的顶层声明重名，诊断只报在 `foo.test.dawn` 的冲突行，可通过 `use std/bytes as b` 或重命名伴生辅助项消歧。
  - **依赖拓扑不致主模块成环**：`foo.test.dawn` 的 `use` 边不计入 `foo.dawn` 的模块依赖图。加载调度只要求 `foo.test.dawn` 排在 `foo.dawn` 以及自身全部 `use` 目标模块之后检查（因此允许测试工具模块 `test_util` 导入 `foo`，同时 `foo.test.dawn` 导入 `test_util`，而不会把生产模块 `foo` 拖入依赖环）。

### 3.3 声明白名单与拒绝规则

伴生测试文件仅承载测试代码与测试辅助，不能改变模块的导出契约、全局 trait 一致性或文档示例归属：

| 声明形式 | 在 `foo.test.dawn` 中 | 理由 |
|---|---|---|
| `use ...` / `use ... as ...` / `use ...{...}` / `use java "..."` | **允许** | 独立导入表；单独执行 `unused import` 检查（主模块与伴生文件互不连坐）。 |
| 私有顶层 `fn` / `type` / `opaque type` / `alias` / `const` | **允许** | 测试辅助函数、夹具类型与测试常量，仅在伴生文件内可见，不进生产产物。 |
| `test "name" { ... }` | **允许** | 伴生白盒测试块；允许 `!io` 与 `assert`，执行语义与行内 `test` 块完全一致。 |
| `pub` 或 `pub(pkg)` 任意声明 | **拒绝** | 伴生文件不可被导入，不存在公开面或包内导出面；报错并提示去掉可见性修饰。 |
| `impl Trait for Type { ... }` | **拒绝** | 防止测试文件向全局 `impl_table` 偷偷注入实例、破坏跨模块一致性或改变主模块行为。 |
| `trait` / `effect` 声明 | **拒绝（首版）** | 首版避免测试专用 trait/effect 派生证据与全局表污染；若确需自定义测试 trait/effect，可在专用模块声明后 `use` 引入（见第七节）。 |
| `test decl`（如 `test f` / `test T.Ctor`） | **拒绝** | 文档示例属于声明所在文件并由 `dawn doc` 提取，应写在 `foo.dawn` 对应声明旁（spec §3.4）；报错并给出明确迁移提示。 |
| `main` 入口特殊检查 | **关闭** | 伴生文件恒设置 `is_entry_module = false`，即使伴生 `main.test.dawn` 里的私有函数名为 `main`，也按普通测试辅助函数处理。 |

### 3.4 CLI 命令矩阵

| 命令 | 对 `*.test.dawn` 的行为 |
|---|---|
| `dawn build <dir \| file>` | **完全忽略**：不加载、不检查、不进 `reach.dawn` 根、不改变 `buildinfo` 生产源码摘要。 |
| `dawn run <dir \| file>` | **完全忽略**：同 `dawn build`。 |
| `dawn emitc <dir \| file>` | **完全忽略**：同 `dawn build`，发射 C 代码逐字节不变。 |
| `dawn doc <dir \| file>` | **完全忽略**：不导出伴生声明，也不采集伴生测试作为文档示例。 |
| `dawn check <dir>` | **同步检查**：加载并检查 `src/` 下全部 `*.dawn` 及同级 `*.test.dawn`（沿袭 spec §10.5 防 bit-rot 原则；改坏主模块私有签名立即暴露伴生测试断裂）；孤儿 `*.test.dawn` 报错。 |
| `dawn check <file.dawn>` | 若传入 `foo.dawn` 且同级存在 `foo.test.dawn`，同步检查 `foo.test.dawn`；若直接传入 `foo.test.dawn`，自动定位并先检查伴生 `foo.dawn`（缺失则报孤儿错误），再检查 `foo.test.dawn`。 |
| `dawn test <dir>` | **全量发现并执行**：执行 `src/` 下所有主模块的行内 `test` 块及所有伴生 `*.test.dawn` 的 `test` 块；孤儿 `*.test.dawn` 报错。 |
| `dawn test <file.dawn>` | 若传入 `foo.dawn` 且同级存在 `foo.test.dawn`，一并执行 `foo.dawn` 与 `foo.test.dawn` 的测试；若直接传入 `foo.test.dawn`，自动加载伴生 `foo.dawn` 并仅执行 `foo.test.dawn` 的测试（缺失则报孤儿错误）。 |
| `dawn test <dir> --closure` | 仅 JVM 驱动支持 `--closure`：按入口 `use` 闭包加载主模块集合，并对集合内每个主模块附带其同级 `*.test.dawn`（若有）。 |
| `dawn fmt [--check] <path>...` | **零改动覆盖**：`fmt` 已按 `.dawn` 后缀遍历，天然支持格式化 `*.test.dawn`。 |

说明：来自 `[deps]` 依赖包的 `*.test.dawn` 在消费者工程执行 `dawn check` / `dawn test` 时**默认不加载**（与依赖包行内测试默认 `dependency_tests = false` 保持一致），避免第三方包的测试夹具拖慢或破坏上游工程检查。

### 3.5 LSP 与编辑器集成

- **零 manifest 确定性映射**：路径判断仅靠后缀规则 `foo.test.dawn` <-> `foo.dawn`，无需读取 `dawn.toml`，文件模式与目录模式行为完全一致。
- **分析与缓存复用**：编辑 `foo.test.dawn` 时，LSP 直接复用工作区模块步骤缓存中已算好的 `foo.dawn` 后置 `Cx`，仅重检 `foo.test.dawn` 单个伴生 AST，不重算主模块与上游依赖；编辑 `foo.dawn` 时，失效 `foo.dawn` 并联动重检同目录已打开的 `foo.test.dawn`。
- **跨文件查询精确落位**：
  - `textDocument/definition` / `hover` / `signatureHelp`：从 `foo.test.dawn` 跳转到主模块私有函数、类型、构造器、字段或常量时，返回 `foo.dawn` 的真实 URI 与字节范围；跳转到伴生辅助项时返回 `foo.test.dawn`。
  - `textDocument/completion`：在 `foo.test.dawn` 内自动补全同时覆盖主模块全部顶层项（含私有）与伴生自身 `use` 引入的成员，不混入主模块私有的 `use` 别名。
  - `textDocument/references` / `prepareRename` / `rename`：在 `foo.dawn` 中查找或重命名私有符号时，将同级 `foo.test.dawn` 中的引用纳入范围；重命名检查同样在内存中重验 `foo.test.dawn`，出现新诊断或解析漂移则拒绝。
- **孤儿诊断**：在编辑器中单独打开失去主模块的 `foo.test.dawn` 时，LSP 在文件首行发布明确诊断，不崩溃、不退化为错误模块名。

## 四、编译器四层改造接缝

本方案不触碰词法器与语法器（`selfhost/src/front/` 零新增 token 或 AST 节点），也不触碰 `compiler-plan/src/manifestv.dawn`；全部改动收口在驱动、检查器、Lowering/测试运行器与 LSP 四层。

### 4.1 驱动层（`selfhost/src/driver/analyze.dawn`、`main.dawn`、`nmain.dawn`）

1. **文件分类与孤儿检测**：在 `walk_tree`（242 行）和单文件入口旁区分普通模块文件 `*.dawn` 与伴生测试文件 `*.test.dawn`。引入显式布尔参数 `include_companions: Bool`：
   - `build` / `run` / `doc` / `emitc` 传 `false`，直接在 `walk_tree` 结果处过滤 `*.test.dawn`，不读盘、不建 `LoadedModule`、不进 `root_sources`（293 行）与 `buildinfo`。
   - `check` / `test` / LSP 传 `true`，将伴生文件配对挂到对应主模块（`companion: Option[LoadedCompanion]`），并对无主模块的孤儿 `*.test.dawn` 或非法多段名（如 `a.b.test.dawn`）产出 `LocDiag`。
2. **依赖收集与检查调度**：伴生文件的 `use` 目标加入普通模块加载队列（保证所需工具模块与依赖包模块已加载），但其依赖边不回写主模块，调度时将全部伴生文件安排在「所有普通主模块完成拓扑检查之后」再逐个检查，天然避免伴生导入引发伪环。
3. **双驱动对称**：`main.dawn` 与 `nmain.dawn` 共用 `driver/analyze.dawn` 的加载开关，保持两套驱动在 CLI 行为与错误文案上逐字节对齐（受 `scripts/native-cli-diff.sh` 守卫）。

### 4.2 检查层（`selfhost/src/check/cx.dawn`、`passes.dawn`、`checker.dawn`）

1. **新增 `check_companion_module(base_cx: Cx, m: Module, env: Map[String, ModExports]) -> (Cx, TModule)`**：
   - 从主模块后置 `base_cx` 构造只读子上下文：保留 `adts`、`adts_by_name`、`ctors_by_name`、`aliases`、`alias_resolved`、`fns`、`fn_origin`、`consts`、`traits`、`traits_by_name`、`impl_table`、`effects`、`effect_infos`、`owner_class`（维系 `sees_through` 透明性）、`dep_package`、`identities` 与 `decl_slots`；
   - 重置导入与单文件状态：清空 `module_aliases`、`module_exports`、`module_fn_sigs`、`imported_names`、`selective_exports`、`import_renames`、`java_classes`、`diags`，并切换 `src_path`、`site_path`、`line_starts`、`source` 与 `mod_path`（标识伴生视角 `<mod_path>$test`）以及 `is_entry_module = false`。
2. **声明白名单预检**：在进入 header pass 前扫描伴生 `Module.decls`，按 §3.3 拒绝 `pub`、`pub(pkg)`、`impl`、`trait`、`effect` 与 `test decl`，给出明确诊断与修改建议。
3. **独立导入与未用检查**：在子上下文上执行 `pass_java_uses` 与 `pass_imports`（4080 行），再运行伴生类型/函数/常量注册、体检查与伴生自身的 `unused_imports` 检查。注意：主模块已有绑定在伴生中均视为已定义顶层名，伴生里与主模块重名的导入别名或声明在伴生冲突行报错，不污染主模块。
4. **不写回导出面**：伴生 `Cx` 绝不参与构造主模块 `ModExports`，也不回写 `AnalysisCarry.impls`。

### 4.3 Lowering 与双后端测试运行器（`selfhost/src/ir/lower.dawn`、`jvm/testrun.dawn`、`c/ctestrun.dawn`）

1. **命名空间防碰撞**：伴生测试文件经 `lower_module`（6509 行）降级为独立的测试专用 `CModule`，其 `owner` 固定为 `<mod_path>$test`（因 `$` 不是合法 Dawn 标识符字符，与任何主模块名、闭包名及字典名零冲突）。
2. **引用主模块私有项**：伴生文件内的函数调用、类型构造与常量读取仍按原 `DeclKey` 指向主模块 `<mod_path>`；伴生辅助函数与测试函数落入 `<mod_path>$test`，即使伴生文件定义了与主模块不重名的新辅助函数也不会干扰主模块符号表。
3. **只进 `dawn test` 路径**：`build` / `run` / `emitc` 阶段连伴生 `TModule` 都不存在，无需在 `reach.dawn`（21 行）增加额外过滤分支；`testrun.dawn` 与 `ctestrun.dawn` 将 `<mod_path>$test` 的测试条目并入测试清单并按测试名与文件位置统一报告。

### 4.4 LSP 层（`selfhost/src/lsp/server.dawn`、`lspq.dawn`、`lspc.dawn`）

1. **文档路径识别**：新增纯函数 `companion_main_path(path)`（去 `.test.dawn` 补 `.dawn`）与 `main_companion_path(path)`（去 `.dawn` 补 `.test.dawn`），不读 manifest。
2. **增量重检**：在 `LspState`（755 行）的工作区分析步骤缓存中，伴生文件以 `(主模块后置 Cx 摘要, 伴生文本, 导入表摘要)` 为键独立记忆；修改伴生文件仅重检伴生单文件，修改主模块则使对应伴生缓存项失效。
3. **跨文件解析表**：`lspq` / `lspc` 在分析伴生文件时，为来自主模块的符号定义记录主模块真实路径与偏移，使 `definition`、`hover`、`references` 与 `rename` 在 `foo.dawn` 与 `foo.test.dawn` 之间双向贯通。

## 五、分刀实施记录与规范同步

实现按四把可独立验证的小刀全部落地，每刀均保持现有测试、零 `Emit-Change` 与双自举固定点零回归：

1. **刀 1（前端加载与检查核心，已落地）**：落地 `analyze.dawn` 的 `include_companions` 分类、孤儿/非法后缀诊断、伴生依赖拓扑，以及 `check/companion.dawn` 与 `checker.dawn` 的 `check_companion_module` 和声明白名单；覆盖 `dawn check` 单文件/目录双驱动正反用例，并完成 M1 至 M8 真编译变异负控实证。
2. **刀 2（Lowering 与双后端 `dawn test`，已落地）**：落地 `<mod_path>$test` 降级与 `jvm/testrun.dawn`、`c/ctestrun.dawn` 双后端测试运行器接线，补齐 §3.4 全部 CLI 矩阵（含 `build`/`run`/`doc`/`emitc` 完全忽略、`buildinfo` 摘要零变化及 ASan/UBSan 清洁实证）。
3. **刀 3（LSP 全套能力，已落地）**：落地 `companion_main_path` / `main_companion_path` 纯路径映射、`driver/incremental.dawn` 的 `comp_memo` 伴生增量复用与 M9 主文件改动失效联动，以及 `definition`/`hover`/`completion`/`references`/`rename` 跨文件 `memfs` 回归测试，并完成 M9 真编译变异负控实证。
4. **刀 4（规范同步与常驻回归接入，已落地）**：同步更新 `docs/spec.md`（§3.4、§10.1、§10.5）与 `docs/spec.en.md`（含译本摘要校验），将本设计文档转正为 `current`，并把伴生测试常驻回归接入既有门禁 `scripts/checker-corpus/` 与 `scripts/spike-native/`（同时打通 `dawn __check` 伴生加载）。由于当前 `push-total` 预算窗口（至 `2026-12-24T09:00Z`，#274）零余量，不在本刀新增 CI workflow 作业或独立脚本目录；独立自动化 M1 至 M9 变异巡检脚本 `scripts/companion-test-contract/` 留待 `2026-12-24T09:00Z` 预算重述窗口统一排入。

## 六、验收标准与变异负控清单

### 6.1 定量验收标准

1. **生产零污染**：对同一项目分别在无 `*.test.dawn` 与存在大量 `*.test.dawn`（含独立 `use` 与私有辅助函数）条件下执行 `dawn build`、`dawn emitc` 与 `dawn doc`，三者输出与 `buildinfo` 源码摘要均 **0 字节差异**。
2. **导入完全隔离**：`foo.dawn` 含 `let bytes = 1`，同级 `foo.test.dawn` 含 `use std/bytes` 并测试 `foo.dawn` 的私有函数与 `opaque type`，`dawn check` 与 `dawn test` 在 JVM 与 native 双后端均 **0 诊断通过**。
3. **孤儿零静默**：删除 `foo.dawn` 仅留 `foo.test.dawn`，`dawn check`、`dawn test` 与 LSP 均返回非零或显式错误诊断。
4. **双后端测试等价**：同一组伴生测试工程在 JVM 与 native 后端执行的通过数、失败断言位置（精确指向 `foo.test.dawn` 行列）与退出码完全一致。
5. **LSP 端到端闭环**：从 `foo.test.dawn` 发起 `definition` / `hover` / `completion` 正确解析 `foo.dawn` 的私有函数与私有类型字段；在 `foo.dawn` 中发起 `references` / `rename` 正确包含并更新 `foo.test.dawn`；编辑 `foo.dawn` 修改私有签名后，`foo.test.dawn` 自动收到更新诊断。
6. **替换现实绕法**：生产工程（如 issue #1127 提及的 `dawnop-site`）可将外置测试迁为同级 `*.test.dawn` 并删除测试拼接脚本，且无需把模块私有辅助函数放宽为 `pub(pkg)`。

### 6.2 变异负控清单（M1 至 M9 均已完成真编译负控实证）

M1 至 M8 已在刀 1 与刀 2 验收中逐项完成真编译变异负控打红与恢复验证，M9 已在刀 3 验收中完成真编译变异负控打红与恢复验证（`incremental.dawn` 旁路 `set.has(rechecked, mf.mod_path)` 时精准击红 LSP M9 测试）。常驻回归现由 `scripts/checker-corpus/`（正例导入隔离、`opaque type` 透视、白名单拒绝与孤儿拒绝）、`scripts/spike-native/`（`companion_ignored` 双端构建运行忽略 `*.test.dawn` + ASan）及 `selfhost` 内联双端测试共同守护；独立自动化变异作业 `scripts/companion-test-contract/` 排入 `2026-12-24T09:00Z` 的 #274 预算重述窗口。

| 编号 | 变异体（破坏的保护点） | 必须打红的断言 |
|---|---|---|
| M1 | 去掉 `walk_tree` 中 `include_companions == false` 过滤 | `dawn build` / `dawn emitc` 产物或 `buildinfo` 零字节对比转红 |
| M2 | 去掉孤儿 `*.test.dawn` 检测 | 孤儿文件 `dawn check` / `dawn test` 退出码断言转红 |
| M3 | 在 `check_companion_module` 中忘记清空主模块 `module_aliases` | 伴生文件未写 `use` 却误用主模块别名的拒绝用例转红 |
| M4 | 在伴生检查后误将伴生 `module_aliases` 合并回主模块 `Cx` | 主模块 `let bytes = 1` + 伴生 `use std/bytes` 隔离用例转红 |
| M5 | 放开伴生文件 `pub` / `pub(pkg)` 拒绝检查 | 伴生 `pub fn` 拒绝用例转红 |
| M6 | 放开伴生文件 `impl` 拒绝检查 | 伴生 `impl Show for T` 拒绝用例转红 |
| M7 | 放开伴生文件 `test decl` 拒绝检查 | 伴生 `test helper` 文档示例拒绝用例转红 |
| M8 | 伴生检查重置 `owner_class = None` 破坏 `sees_through` | 伴生测试构造/解构主模块 `opaque type` 的白盒用例转红 |
| M9 | LSP 编辑 `foo.dawn` 时跳过伴生缓存失效 | 修改主模块私有签名后伴生文件未收到断裂诊断的 LSP 探针转红 |

## 七、不做的（理由）

1. **不在 `dawn.toml` 增加 `[test] roots` 与按路径同名授予友元访问**：同时增加 manifest schema 复杂度与「按相对路径碰巧同名即获私有权限」的隐式魔法；重命名 `src/a/foo.dawn` 而忘改 `test/a/foo.dawn` 会造成静默权限漂移，且无 `dawn.toml` 的单文件模式（`dawn test foo.dawn`）完全失效。
2. **不引入 `@testable use`、`-Xfriend-paths` 或第四档可见性**：沿袭 [package-visibility-design.md](package-visibility-design.md) §二的明确原则，可见性只保留模块私有、`pub(pkg)`、`pub` 三档，绝不为测试给可见性系统打洞。
3. **不允许伴生文件声明 `impl`、`pub`、`pub(pkg)`、`trait`、`effect` 或 `test decl`**：`impl` 会改变全局一致性，`pub`/`pub(pkg)` 制造不可导入的伪导出面，`test decl` 是 `dawn doc` 归属主模块声明的文档示例；禁止它们可保持伴生文件严格单向、零副作用。
4. **不支持一对多伴生测试文件（如 `foo.a.test.dawn` / `foo.b.test.dawn`）**：多份伴生文件会破坏 1 对 1 确定性映射，并立刻引出伴生文件间能否互相引用与共享测试夹具的新设计面；单个模块若大到需要拆分多份白盒测试，应先按职责拆分生产子模块，或把共用夹具放进独立测试辅助模块。
5. **不在本提案内引入条件编译（`#[cfg(test)]`）或顶层黑盒集成测试目录 `test/`**：条件编译会使单一源码树出现多套语义；若未来确有独立于 `src/` 的包级/黑盒集成测试需求（例如迁移 `selfhost/src/contract/`），应另立极简的「`test/` 仅见 `pub(pkg)` 与 `pub`、无模块私有特权」提案，绝不与模块私有白盒测试混为一谈。
6. **不要求 `selfhost/src` 立即采用伴生测试文件**：`selfhost/src` 受当前发布种子（`v0.107.0`）语言边界约束；本特性落地并随新版本推进种子之前，编译器自身测试仍保持行内 `test` 块与 `selfhost/src/contract/` 不变。
