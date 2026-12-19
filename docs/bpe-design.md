# 纯 Dawn 字节级 BPE 分词包设计（`packages/bpe`）

> 状态：current

## 1. 背景与目标

在纯 Dawn 零 Python 推理引擎（目标覆盖 `Qwen2.5-0.5B`、`Llama-3.2-1B` 与 GPT-2 系列）中，词元编解码器必须摆脱 Python `tokenizers` / `transformers` 依赖，在 JVM 与 Native（及 ASan/UBSan/LSan）后端产出与 HuggingFace `tokenizers` 逐位一致的 token ID 与字节流。

`packages/bpe` 的设计目标如下：

1. **最小零外部依赖**：仅依赖仓内 `packages/json`（`json3`，开启 `duplicates = Reject` 拒收重复键），零 Python、零 C FFI、零 Java、零 `!Gpu`；仅文件加载入口 `load_file` 使用 `!Fs`，其余编解码与流式解码均为纯函数。
2. **完整兼容 HuggingFace `tokenizer.json`（BPE 模型）**：
   - 校验 `model.type == "BPE"`，严格解析 `model.vocab`（拒收负 ID 与重复 ID）、`model.merges`（同时支持传统 `"a b"` 空格分隔字符串与 Llama-3 / 新版 `tokenizers` 的 `["a", "b"]` 两元素字符串数组）、`model.unk_token` 与 `model.byte_fallback`；
   - 解析 `added_tokens`（`id`、`content`、`special`、`lstrip`、`rstrip`、`single_word`、`normalized`），校验与 `model.vocab` 的 ID 一致性；
   - 解析 `pre_tokenizer`，自动识别 **Qwen2.5（区分大小写与 `(?i:...)` 两种官方正则变体）**、**Llama-3** 与 **GPT-2** 预分词模式，同时支持调用方通过 `PreTokenizerKind` 显式指定。
3. **100% 无损 GPT-2 / HF `ByteLevel` 256 字节双射**与**流式 UTF-8 增量解码（`StreamDecoder`）**：跨 token 拆裂的 2/3/4 字节中文或 Emoji 绝不提前吐出 `U+FFFD`，拼齐合法 UTF-8 码点后立即输出。

## 2. 模块划分与职责边界

`packages/bpe/src/` 拆分为四个单向依赖的小模块，保证每个方法远低于 HotSpot 8,000 字节上限：

1. `byte_level.dawn`：GPT-2 / HF 标准 256 字节与 Unicode 码点双射（`33..126`、`161..172`、`174..255` 自映射，其余 68 个字节顺序映射至 `U+0100..U+0143`），提供 `byte_to_char`、`char_to_byte`、`encode_bytes` 与 `decode_to_bytes`（对非双射码点 fail-closed 报错）。
2. `pretok.dawn`：不引入通用正则引擎，直接用可审计的确定性 Unicode 字符分类扫描器实现 Qwen2.5、Llama-3、GPT-2 与纯 ByteLevel 四种预分词规则：
   - 复用 `std/char.is_letter`（编译器内置 Unicode `\p{L}` 表）与 `std/char.is_digit`（并补齐常见 `\p{Nl}`/`\p{No}` 范围以对齐 Unicode `\p{N}`）；
   - 独立提供符合 Unicode `White_Space`（25 个标准码点，含 `U+00A0` 与 `U+3000`）的 `is_unicode_space`，避免与 Java `Character.isWhitespace` 在 `0x001C..0x001F` / `0x00A0` 上产生偏差；
   - 严格遵循 `fancy-regex` 左到右有序分支匹配语义，包括 `\s*[\r\n]+` 的贪婪回溯语义与 `\s+(?!\S)` 的前瞻回退语义。
3. `stream.dawn`：流式 UTF-8 增量解码器 `StreamDecoder`，逐字节状态机严格遵循 RFC 3629（拒收过长编码、代理区 `U+D800..U+DFFF` 与 `> U+10FFFF`），仅暂存末尾尚未凑齐的合法多字节前缀（最多 3 字节），立即输出完整合法片段，并对真正非法字节及 `flush` 时残留的截断尾部安全转为 `U+FFFD`。
4. `bpe.dawn`：主入口模块，承载 `Tokenizer`、`AddedToken`、`BpeError`、`from_json`、`from_json_with_pretok`、`load_file`、`encode`、`encode_ordinary`、`decode`、`decode_bytes`、`vocab_size`、`token_to_id`、`id_to_token`、`stream_decoder`、`push_token` 与 `flush`。

## 3. 核心算法与关键取舍

- **特殊词元优先切分**：`added_tokens` 按 `(len(content) 降序, id 升序)` 排序，在预分词前执行最左最长匹配，完整处理 `single_word` 词边界与 `lstrip`/`rstrip` 空白吞并；解码时 `added_tokens` 绕过 `ByteLevel` 逆映射直接按原始 UTF-8 输出，与 HuggingFace `tokenizers` 行为一致。
- **确定性 BPE 合并**：对每个预分词片段先转 UTF-8 字节再做 `ByteLevel` 单字符展开，每步选取全局最小 `(rank, 左端索引)` 的相邻符号对合并，与 Rust `tokenizers` 的 `BinaryHeap<(rank, pos)>` 语义逐位一致；单次 `encode` 调用内按片段做只读局部记忆化以加速重复词。
- **Fail-Closed 解析与解码**：非法 JSON、重复对象键、`model.type != "BPE"`、负 ID 或冲突 ID、未知/不支持的 `pre_tokenizer` 结构、未知 token ID 解码以及缺失词表项均返回显式 `Err(BpeError)`，绝不静默丢弃或回退。

## 4. 验证契约

- Dawn 内联单测在 JVM、无 Java 原生 `dawnc` 与 ASan/UBSan/LSan 三条链路上必须全量通过，覆盖 256 字节全双射、字符串与数组双格式 `merges`、Qwen2.5/Llama-3/GPT-2 预分词边界、特殊词元与 `StreamDecoder` 跨多字节零 `U+FFFD` 拼接。
- 通过真实 HuggingFace `tokenizers` 库进行双向跨实现差分对拍（涵盖 Qwen2.5 与 Llama-3 完整 `tokenizer.json` 配置、中英混排、代码、数字、标点、`\r\n` 换行、Emoji 与对话模板特殊词元），要求 `encode` Token ID 列表 100% 逐位一致且 `decode` 文本逐字节一致。

## 5. 不做的（理由）

1. **不做通用正则引擎**：`packages/bpe` 面向生产 LLM 词表（Qwen2.5、Llama-3、GPT-2），直接编写确定性 Unicode 分类扫描器在可审计性、无回溯灾难风险与两端一致性上远优于自研通用 PCRE/fancy-regex 引擎；未来若接入新模型家族只需新增一个显式 `PreTokenizerKind` 变体。
2. **不做 SentencePiece Unigram / WordPiece 模型**：当前旗舰推理目标 `Qwen2.5` 与 `Llama-3.2` 均为字节级 BPE；不在未需求前引入 Unigram Viterbi 或 WordPiece 解析复杂度。
3. **不做训练（`BpeTrainer`）与 `post_processor` 模板拼装**：推理引擎仅需确定性加载、编码、解码与流式解码；对话模板与 BOS/EOS 拼装属于上层模型推理管线职责，不由基础分词包强绑定。
4. **不做 Unicode NFC/NFKC 通用规范化表**：`Qwen2.5` 与 `Llama-3.2` 官方 `tokenizer.json` 均不含破坏字节双射的复杂规范化器（`normalizer` 为 `null` 或 `NFC` 仅在少数旧模型出现）；首版保持最小体积，后续按实测模型需求再增量扩展。
