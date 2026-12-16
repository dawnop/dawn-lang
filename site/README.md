# site/ — Dawn 语言网站（M5）

静态站点，**生成器用 Dawn 写**（dogfood M4 的模块系统 / Map / 字符串 API）。
产物是 HTML + CSS（代码高亮在构建期完成）；除演示页自己的挂载脚本外，内容页的脚本只有每页共用的 `theme.js` 与搜索的 `search.js`；nginx 托管。唯一的例外是
Playground——它带一份编辑器 bundle，并需要后端的 `/api/run`、`/api/check`。
每页都加载 `theme.js`（亮暗主题的恢复与切换、窄屏目录折叠），首页另有自己的 `home.css` 与
`home.js`（日月轮转、计数）。无脚本时每页照样完整可读；设计与取舍见
[docs/site-home-design.md](../docs/site-home-design.md) 与 [docs/site-pages-design.md](../docs/site-pages-design.md)。

- 域名：`https://dawnlang.org`（与 GitHub 仓库名一致）
- 验收：站点上线，且生成它的程序是 Dawn 写的；生成器 JVM 与 native 跑出的
  `dist/` **逐字节一致**——由 `scripts/site-dist-diff.sh` 管着（进了 CI）。
  2026-10-20 起 `site/build.sh` 用 native（dawnc）出站，发布的是 native 产物，JVM 产物是
  对照基准；两边不一致就是某个后端的缺陷，不改生成器去迁就。
  这一条曾经只是一句话：2026-08-05 之前没有任何东西跑它，而人手跑的 `diff -r`
  直接读工作树，分不清「两个后端不一致」和「两次构建之间输入被改了」——2026-08-04
  真把后者报成了前者。现在两个后端都跑在**同一份输入快照**上，工作树怎么动都进不来。
  同期发现：生成器里两行 `use java`（favicon 那次带进来的）让它**根本无法编到 native**，
  于是这条「传统」有一个里程碑是空的；那两行已换成 `io.read_bytes`/`write_bytes`。

## 目录

```
site/
├── src/            # 生成器（纯 Dawn，dawn run site 直接跑）
│   ├── main.dawn   # 组装：读 docs/ + examples/ → 写 dist/
│   ├── gen/home.dawn  # 首页「Horizon」：自己的壳、页上程序、数字（DAWN_SITE_FIG_*）
│   ├── gen/copy.dawn  # 首页文案（`## key` 分节的 Markdown），不再是 Dawn 里的字符串字面量
│   ├── gen/assets.dawn  # 共用资产的语言检查：CSS `content:` 注入的字，两棵树各一份
│   ├── gen/fingerprint.dawn  # 资产文件名里的内容哈希（sha2），配 /assets/ 的 immutable 头
│   ├── gen/crawl.dawn  # sitemap.xml、robots.txt、404.html、根目录 favicon.ico
│   ├── md/         # Markdown 子集解析器
│   ├── hl/         # Dawn 语法高亮 tokenizer（构建期）
│   └── html/       # 转义、模板壳、TOC、slug
├── assets/         # style.css 等文本资产（内容不变，名字带哈希后拷入 dist/assets/）
│   └── fonts/      # 首页的 JetBrains Mono（Regular/Medium woff2 + OFL），自托管
├── pages/          # 站点专属内容（home.md 正本 / home.zh.md 译本；首页每段程序的 .dawn
│                   # 或指向项目的 .project，加实测输出 .out，doc-check 逐字节对拍）
├── play-ui/        # Playground 编辑器（TS + CodeMirror 6，npm 构建）
│   └── samples/    # 侧边栏的起手程序：真 .dawn + 实测 .out，由 samples.ts 用
│                   # Vite `?raw` 内联。以前是 TS 模板字符串里的代码，任何按 .dawn
│                   # 找的工具都看不见它——v0.43.0 退役 fn lambda 时就漏了这里，
│                   # 八个版本里侧边栏一直发着编不过的程序。现在 doc-check 跑它们
├── sample/         # 手写验收样张 —— 渲染以此为准绳（验收样例先行）
└── dist/           # 产物（gitignore）
```

内容单一来源 = 仓库根的 `docs/*.md` 与 `examples/**`，**不复制不搬家**。

## 语言：英文是默认，中文是译本

**站点默认语言是英文**：`/` 出英文，同一路径的中文版在 `/zh/`，两页互挂 `hreflang`
（`x-default` 指英文）、导航条上有互跳入口。**每一页都成对**：首页、教程、示例、标准库、
规范、设计史（导航标签 History / 设计史，2026-10-01 起；文档冻结在 M7）、Playground、
Demo。唯一不成对的是 404 页：它在任何一个找不到的地址上被返回，链接一律从站点根写起。
页脚也按语言出，并印出构建用的 `VERSION` 与短 commit（`site/build.sh` 经环境变量
`DAWN_SITE_VERSION`/`DAWN_SITE_COMMIT` 传给生成器；不设就不印）。

多数对子里英文是正本，方向是刻意反过来的：**派生的那一份才会腐烂**，而对外那一层的读者
大多不读中文。让英文当派生物，等于把腐烂藏在最多人看、最没人校对的那一面。反过来腐烂落在
中文上，而中文的读者是作者本人。**规范与设计笔记是唯一的例外**（2026-08-07）：它们是活
文档，每次改语言都在中文里改，所以中文是正本、`spec.en.md`/`design.en.md` 是译本——摘要
门禁两个方向都一样盯。

配套是机器强制的：首页文案从 `site/src/gen/pages.dawn` 的字符串字面量搬进了
`site/pages/home.md`（正本）与 `home.zh.md`（译本），译本头上带
`<!-- doc-check: translation-of site/pages/home.md @ <digest> -->`；英文一改、中文没跟，
`scripts/doc-check.py` 就红。摘要怎么算（重排不算改、代码块逐行算改、版本号不算）
写在那个脚本的 `translation_digest` 里。**改文案先改英文。**

上面这套只管**经过 `Lang` 的字符串**。`style.css` 两棵树共用、又不经过生成器，所以
`content:` 注入的字曾整整绕开双语化：英文页的输出块角标写着「输出」，从首页翻译那天起
一直到 2026-08-08（读者报的）。现在默认写英文、中文由 `html[lang="zh-CN"]` 覆盖，
`site/src/gen/assets.dawn` 在每次构建里盯三条：未限定的 `content:` 不许带中文；
选择器只能钉站点真发得出的 `lang`；带字的 `content:` 必须每种语言各有一份。

## 资产缓存

`/assets/` 由 nginx 发 `Cache-Control: max-age=31536000, public, immutable`——这句话是对
**URL** 的承诺：这个地址的字节永不改变。而站点一直把它挂在 `style.css` 这种名字上，于是
改样式对老访客等于没改：他们手上那份要到 2027 年才过期。2026-08-07 修的输出块角标就是
这么被卡住的。

改的是名字，不是响应头。`gen_assets` 把每个资产按内容算 sha256、取前 8 位嵌进文件名
（`style.<hash8>.css`），页面只链这个名字；字节一变名字就变，缓存里的旧副本再也不会被
请求，而 `immutable` 从此是真话。哈希只依赖字节，所以 `scripts/site-dist-diff.sh` 的
JVM/native 逐字节对拍照旧成立。

每个资产**同时**再写一份原名（`style.css`）。这是过渡件不是第二份资产：HTML 每次访问都
回源校验，一两次访问后没人再问原名了；但改动上线那一刻，手里还揣着旧 HTML 的访客问的
正是原名，而 `redeploy.sh` 用 `rsync --delete`——少了这份别名他们拿到的是 404 和一张
没有样式的页面。等旧 HTML 不再可能留在任何缓存里，这份别名就可以删。（2026-12-14 起
`redeploy.sh` 不再整树 `--delete`：先传新指纹资产、再传页面，上一版的指纹资产多留一次
部署，见 [docs/site-cdn-design.md](../docs/site-cdn-design.md) 第八节。）

两道门禁盯着这件事，各盯一个方向：`gen/assets.dawn` 的别名配对（丢了原名 → 老访客 404；
丢了哈希名 → 又回到不带版本的 URL），`gen/links.dawn` 的链接检查（页面链进 `assets/` 的
每个引用都必须带哈希——只查存在与否是查不出来的，两个名字都在盘上）。

demo 页的 wasm 和 DOM 桥走同一条路，但多两笔。一是桥的四个 `.mjs` **相互 import**，
哈希改了名字，所以 `emit_bridge` 按依赖序（wasi ← reactor，dom ← app）把每个
import 说明符改指到目标真正拿到的名字上；改不动就 panic，因为一个指向不存在文件的
import 是这个站点任何检查都看不见的（`gen/links` 只读 `href=`/`src=`）。二是页面
要 fetch 的 wasm 写成元素上的 `data-wasm=`（而不是脚本里的字符串），就为了让链接
检查照常管它。

## 信息架构（URL 映射）

| 路径 | 内容 | 来源 |
|------|------|------|
| `/` | **首页（英文，正本）**：hero、三个概念、两个后端（数字来自 `scripts/site-figures.sh`）、GPU、安装 | `site/pages/home.md` + `hero`/`feat_*`/`hello.dawn`、`gpu_fake.project` 与同名 `.out` |
| `/zh/index.html` | 首页（中文译本）：内容同上 | `site/pages/home.zh.md` + 同一批 `.dawn`/`.out` |
| `/tutorial/{01..20}.html` | 教程 20 章，每章一页，带上一章 / 下一章 | `docs/tutorial.md` 按 `##` 切分 |
| `/tutorial/index.html` | 教程目录页 | 同上（章标题清单） |
| `/spec.html` | 语言规范单页 + 侧栏 TOC | `docs/spec.en.md` |
| `/zh/spec.html` | 同上（中文正本） | `docs/spec.md` |
| `/design.html` | 设计史（D1–D7 决策 + 里程碑，冻结在 M7） | `docs/design.en.md` |
| `/zh/design.html` | 同上（中文正本） | `docs/design.md` |
| `/examples/index.html` | 示例陈列页：按 `examples/<组>/` 分组，每例一句描述（取自文件头注释的第一段） | `examples/**` + `gen/examples.dawn` 的分组表 |
| `/examples/{name}.html` | 每例一页：CI 跑的命令与它逐字节核对的输出、高亮源码（多文件项目按模块列出；单文件示例带 Playground 链接）。项目的描述依次取 `README.md` 首段、与项目同名的文件、`main.dawn` | 同上 + `scripts/example-main-contract/registry.json` |
| `/stdlib.html` | 标准库 API 参考 + 侧栏 TOC：内建类型、prelude、预置 trait、每个 std 模块（函数 / 类型 / impl，模块按字母序；`std/gpu` 的 149 个 `*_ref` 参考 kernel 折进一个默认收起的组，锚点与搜索照旧），文档注释按 Markdown 渲染 | `site/pages/stdlib.md` + `dawn doc --stdlib` |
| `/playground.html` | 在线编辑器：CodeMirror 6 + Dawn 高亮、实时诊断、补全；运行/检查打后端 | `site/play-ui/`（npm 构建，产物由 `gen_assets` 搬进 `dist/assets`） |
| `/tea.html` | **浏览器 demo**：两个 wasm reactor（计数器 + 键控待办）挂在页面上跑 | `examples/projects/tea_dom_{counter,todo_keyed}`（`site/build.sh` 编译成 wasm）+ `packages/tea-dom/js/*.mjs`（桥），二者都由 `gen_assets` 搬进 `dist/assets` |
| `/zh/tea.html` | 同上（中文译本；两个应用本身画的是英文） | 同上 |
| `/assets/search-{en,zh}.json` | **搜索索引**（每语言一份：stdlib API + 模块/分组标题、规范与设计史的 h2/h3、教程 20 章及其 `###` 小节、示例与站内页面） | `dawn doc --stdlib` + `docs/spec*.md` / `design*.md` / `tutorial*.md` + `examples/**` + 导航表，全部由 `gen/search.dawn` 派生 |
| `/assets/tea-search.wasm` | 搜索面板本体（wasm reactor），每页页头按钮首次触发才 fetch | `examples/projects/tea_dom_search`（`site/build.sh` 编成 wasm）|
| `/sitemap.xml`、`/robots.txt`、`/404.html`、`/favicon.ico` | 给爬虫与输错地址的人：sitemap 从写好的页面读回、排序；404 页需服务器配 `error_page 404 /404.html`（配置在仓库外） | `gen/crawl.dawn` |

## 站内搜索

页头一个按钮 + `⌘K`/`Ctrl-K`。面板是**第三个 wasm reactor**
（`examples/projects/tea_dom_search`），和 demo 页那两个走同一座桥；页面这边只有
`site/assets/search.js`（普通脚本，不是模块），负责三件事：绑按钮与快捷键、**首次触发时**
（或指针移上、焦点落到按钮时，意图预热）才起一个 module worker、动态 `import()` 桥的页面一半并 fetch
reactor 与索引、以及在每条回复应用之后看一眼文档里有没有 `a[data-goto]`（Enter 留下的那条指令），
有就跳过去。reactor 跑在 worker 里，主线程只应用补丁；桥按线程打成两个文件
（`tea-remote.mjs`、`tea-worker.mjs`），理由与实测见 `docs/site-search-design.md` 第十二节。

**懒挂载不是优化，是硬约束**：reactor gzip 后约 150KB、索引四十几 KB，急切挂载就是一次
首屏回归，而绝大多数读者从不搜索。没有 wasm 工具链的检出里 reactor 是占位文件，
`mount` 抛错、面板里写一行为什么，其余页面一个字都不变——和 demo 页、Playground 编辑器
是同一笔交易。

索引是**构建产物，绝不手维护**。每一行都从它指向的那页所来自的文件里派生出来，锚点尤其：
`gen/stdlib.dawn` 的 `api_rows` 和发 id 的那几个函数在同一个文件里，两者由那里的一个
test 对着；`render_doc` 的 TOC 就是页面上的 TOC，所以 `#s6-5` 不可能和标题各走各的。
索引写成一串**定长五元组**（`[group, title, detail, note, href]`）而不是对象，因为本仓
JSON 渲染器的键序是哈希的事实，而 `site-dist-diff.sh` 对这份文件逐字节对拍。

索引里的 href 是全站唯一一批「生成器写出来、程序在 wasm 那边读、读者敲字之前不出现在任何
文档里」的 URL——`hrefs_of` 看不见它们，别的东西也不看。所以 `gen/links.dawn` 多了一段：
把 `dist/assets/search-*.json` 也拆开，每个 href 连同 `#fragment` 一起对着写出来的页面查。
2026-08-30 上线时是 680 条。

跨越一次开关面板的状态归页面，因为 guest 够不着。一是分享的查询：带 `?q=` 打开的页面直接落在
结果上，所以搜索能当链接分享；`?q=` 只在读者点面板底栏的「复制链接」时才写进地址栏（`replaceState`，
不进历史），随后复制的就是这个地址；输入时地址不动，关面板时清掉（不用 `#q=`，因为本站的 fragment
一律是锚点）。二是最近搜索，在 localStorage 的 `dawn-search-recent`（最多五条）。两者都经 flags
交给 guest，guest 只读。guest 的删除、清空与复制链接按钮都不带监听器，只带 `data-forget` /
`data-copy-link` 属性，由 `search.js` 改写存储并重新 init、或写地址并复制；「已复制」是 `search.js`
在挂载点上加 `is-copied`，由样式表切到 guest 已经画好的那条文案。
空查询时的「从这里开始」三条不写在 guest 里，是索引顶层的 `start`（行号数组，由 `gen/search.dawn` 按行的身份挑出，缺一条就构建失败），所以标题与 href 都是
那一行自己的、已被 `gen/links` 查过的。

正文是第二份索引 `search-body-{en,zh}.json`（格式见 `docs/site-search-design.md`），挂载点
`#dawn-search` 的 `data-search-body` 指向它。它是一份几 KB 的清单（节表与倒排块名单），比面板更懒：
输入框**第一次出现非空查询**时才 fetch，每页至多一次；版本号是 3 才收下，然后 `search.js` 带着它
重新 init 一次 guest（保留输入框的文字、焦点与光标），清单从此和标题一样是 guest 的只读状态，不过线。
清单里没有词也没有正文：词与倒排按词序切成 `assets/search-index/<lang>/` 下的块，每节的段落文本是
`assets/search-text/<lang>/` 下的一个小文件（名字都带内容指纹，清单按名指它们）。guest 对查询里的词
二分清单、用 `Fetch` 命令向 worker 要所在的块，对屏幕上看得见的行同样要片段，到了并入同一个只读状态并重排；
块没到齐时只答标题，没到的行先只画标题与出处。构建时 `site/search-budget.sh` 量清单、最大的块、最大的片段
与固定样例查询的首查字节（`site/search-queries.txt`、`site/search-budget.txt`），任一超预算构建失败。
fetch 失败或版本不认识时面板照旧只搜标题，底栏照旧写「只搜标题与 API 名，不搜正文」。

标题与正文都零命中时，guest 对查询里缺的英文词在两份词表里找首字母相同、编辑距离 ≤1（五个字母起 ≤2）
的词，换上后重查，有结果就在无结果态里提一条「Did you mean `handle`? 9 results」（结果数是重查真算的）；
点它或按 Enter 把建议填进输入框再搜。从不自动纠正，汉字不算编辑距离（设计文档第十节）。

## 渲染约定

- **Markdown 子集**（docs 实际用量驱动，遇到解析不了的语法**报错退出**，
  生成器兼任 docs 的 lint）：
  - 块级：`#`/`##`/`###` 标题、段落、围栏代码（带语言标记）、无序列表（嵌套）、
    有序列表、表格、引用、`---` hr。
  - 行内：`` `code` ``、`**bold**`、`*em*`、`[text](url)`。行内码优先于表格分列
    （单元格里的 `|` 在反引号内不作分隔）。
- **围栏语言**：`dawn` → 构建期高亮，教程里另挂 Playground 链接；`dawn skip-check` →
  解析成 `Fragment`，同样高亮但**不挂** Playground 链接（它不是能单独跑的程序，链过去
  必然失败）；`dawn run deps=tileir` → 解析成 `Program`（带包名），与其后的 `output` 仍合成
  一个窗口、窗口条标 `dawn · tileir`，但**不挂** Playground 链接（Playground 只跑单文件、
  没有包）；`output` → 输出块（CSS 加角标，英文页 Output、中文页「输出」）；其余
  （`bash`、裸块）→ 只转义不高亮。
- **转义**：文本位置用 `escape_html`（`&<>`），属性值一律用 `escape_attr`（再加 `"`，#316）。
- **锚点**：标题用编号 id（`#s2-3` = 第 2 节第 3 小节），不做中文 slug。
- **高亮类名**（GitHub Light 配色）：`k` 关键字、`t` 类型/构造器（大写首字母）、
  `f` 定义名（`fn` 后的标识符）、`s` 字符串、`i` 字符串内 `$` 插值、`n` 数字/布尔、
  `c` 注释。函数**调用**不着色（tokenizer 保持行级简单）。
- **资产搬运**：CSS 等文本用 `read_file`/`write_file`；品牌标记（`logo.svg` 与由它渲染出的
  favicon / 触摸图标 / og:image，见 `scripts/render-brand.py`）用 `io.read_bytes`/`write_bytes`
  逐字节拷——SVG 是文本也照拷，被哈希的必须就是被写出的那串字节（曾经是 `use java` 的
  `FileInputStream`，那让整个生成器编不到 native，见开头的验收条）。
- 生成后扫一遍内部 `href`，断链即失败退出。

## 分刀进度

- [x] 刀 0：验收样张（`sample/tutorial-04.html`、`sample/spec-excerpt.html`）+ 本 README
- [x] 刀 1：stdlib IO 补齐（`list_dir` / `is_dir`；`write_file` 自动建父目录）
- [x] 刀 2：`dawn doc`（`##` 文档注释提取 + `--builtins` JSON）
- [x] 刀 3：Markdown 子集解析器（Dawn）
- [x] 刀 4：Dawn 语法高亮器（Dawn）——中途顺手给语言加了反引号 raw string（0ae0a75）
- [x] 刀 5：HTML 渲染 + 模板 + CSS（Dawn）
- [x] 刀 6：main 组装 + 全量生成 + 断链自检（32 页 / 318 内链）
- [x] 刀 7：验证（31 个 test 块绿；`fmt --check` 干净；**JVM 与 native 产物逐字节一致**——
      当时是人手跑的，2026-08-05 才变成门禁 `scripts/site-dist-diff.sh`）
- [x] 刀 8：部署 `dawnlang.org`（nginx + 通配符证书 + `redeploy.sh`）——
      2026-07 上线，此后一直在跑

## 构建

Playground 补全表在 npm 的 prebuild/predev/pretest 中通过
`site/dawnc.sh` 选择的 `dawnc doc --builtins` 每次重新生成。
独立 npm 与整站构建共用入口，`DAWNC_BIN` 优先；不再读取旧的
`site/build/builtins.json`。工具或 JSON 失败会停止构建，不回落 JVM。
工具和数据的显式制备与消费分开：`site/prepare.sh` 通过 native-seed launcher 冷产当前源码的 native 工具
（不启动 JVM），复制进 `site/build/native/tools/<key>/` 并独立复验；解包固定 JDK 21 class 数据只在 metadata
缺失时需要 JAVA_HOME 或 `--jdk`，并写入独立身份收据。离线制备要求 `.dawn/native-seeds` 已预置，
未预置会明确失败，不回退 JAR；回执或 tools 目录损坏同样拒绝并提示清理步骤。之后
`site/build.sh` 只读已验证收据，不启动 Java，不读取 JVM stamp。所有十四包都由
native doc 生成；web-jvm 显式传入原始元数据，没有 JVM 回退。部署前也先执行准备。
收据、完整包清单与 fresh bundle 的边界见
[建站输入设计](../docs/site-native-inputs-design.md)。独立 npm/playground 的工具选择合同保持。

```bash
site/prepare.sh --jdk "$JAVA_HOME"
site/build.sh          # fresh native 文档 → play-ui → tea reactors → native 生成器 → 搜索预算
# 三个 wasm 需要带 wasm32 sysroot 的 clang；完整可部署构建必须制备真实资产：
DAWN_WASM_CC=/usr/bin/clang-20 site/build.sh
# 工具与 SourcePlan 清单程序的收据、生成器、探针缓存位于 site/build/native。
# 文档不使用 JSON 缓存；每次生成 stdlib 与十四包，核对后晋升 site/build/doc-inputs。
# 原始 class 与独立 manifest 位于 site/build/java-metadata，受版本控制的 site lock 认证。
# 删除文档、dist 与生成器/probe 缓存仍可在没有 Java 的环境中 build。
./bin/dawn test site   # 生成器测试

# 首页那四段代码（hero + 三张特性卡）真的编译、真的跑，输出对着同名 .out 比：
./scripts/doc-check.py
# 两个后端的 dist 逐字节对拍（输入先快照，工作树动了也进不来）：
./scripts/site-dist-diff.sh
```

站点的内容源是 `docs/**` 与 `examples/**`：**改了它们的提交一合进 main，就得跑一次
`site/redeploy.sh`**——CI 只重建 `dist/` 用来对拍，不发布。2026-08-07 漏了这一步，
线上的规范页旧了两天；2026-09 又落后了三周，页脚现在印着构建版本，落后一眼可见。

`redeploy.sh` 默认 `DAWN_WASM_CC=clang-20`，并且三个 reactor 只要有一个缺失、是占位
文本、或不是本次构建新编出来的，就拒绝 rsync（#319）。它还要求调用者给出 ssh 目标
`DEPLOY_HOST`（不能是站点主机本身）与缓存类型 `DAWN_SITE_CDN=cloudflare|qiniu|none`，
清理或回读失败即非零退出（`playground/deploy/DEPLOY.md` 的 “The site deploy and its cache”）。`build.sh` 本身仍然只警告——
CI 没有 wasm 工具链，其余页面照样要建出来。
