# `packages/llm`：纯 Dawn 大语言模型前端与参考推理编排设计

> 状态：**current**（Wave 1 / P1-2 Stage F1-2 落地设计，依赖 `packages/json` 与 `packages/safetensors`）

## 1. 背景与定位

Dawn 的 GPU 算子谱系已完成从 GEMM、RMSNorm、RoPE、SwiGLU 到 GQA FlashAttention、PagedAttention（N11）与融合 QK-Norm + RoPE + Paged KV-Cache Append（N17）的底层计算覆盖，而 `packages/safetensors`（Stage F1-0）提供了基于 `std/io` `!Fs` 的零 Python 流式权重读写基础。要将上述组件拼装为端到端零 Python 的纯 Dawn 大语言模型推理引擎（Stage F1，目标模型涵盖 `Qwen2.5-0.5B` 与 `Llama-3.2-1B`），中间还需要一层与设备后端解耦、完全可验证的模型前端与编排包。

`packages/llm` 承担这一核心中间层，定位为：

1. **零 Python、零 C FFI、零 Java、零 `!Gpu` 强绑定**：仅依赖 `json = "../json"` 与 `safetensors = "../safetensors"`，在无 GPU 的 CI 环境中可于 JVM、Native 以及 Native ASan/UBSan/LSan 下毫秒级全量运行测试。
2. **契约先行的 fail-closed 解析与规划**：在任何权重加载或 GPU 显存上传之前，将 HuggingFace `config.json` 与 `model.safetensors` 全部结构约束一次性核验完毕，杜绝静默截断、形状错位、重复键覆盖或未支持超参数泄漏到运行期。
3. **与 N11/N17 对齐的纯 Dawn Paged KV-Cache 块表管理**：以纯函数状态转换管理物理页池、逻辑序列块表、跨页追加与 Copy-on-Write 前缀共享引用计数，直接输出物理槽位映射 `slot = block_id * page_size + offset` 与 CoW 拷贝指令。
4. **纯 Dawn 端到端参考前向引擎**：直接从 `safetensors.SafeFile` 流式解码 `BF16`、`F16`、`F32` 权重，完整执行 Qwen2 与 Llama-3 因果 Transformer 前向计算（支持非 2 次幂 GQA 如 7:1、QKV bias、Half-Split RoPE 含 Llama-3 频率分段缩放、Tied/Untied LM Head 及增量 KV-Cache），为后续 GPU 推理执行路径提供逐层隐状态与贪心/采样对拍神谕。

## 2. 包边界与模块划分

包名 `llm`，初始版本 `0.1.0`（`schema = 1`），位于 `packages/llm/`，依赖项为：

- `json = "../json"`（`json3`，开启 `Duplicates.Reject`）
- `safetensors = "../safetensors"`

源码分为七个职责单一的模块（位于 `packages/llm/src/`）：

1. `config.dawn`：HuggingFace `config.json` 解析、架构判别（`Qwen2` / `Llama`）、Llama-3 `rope_scaling` 参数解析与维度/超参数严格校验。
2. `weights.dawn`：基于 `ModelConfig` 生成精确权重清单（`TensorSpec`），对照 `SafeFile` 或 `SafeHeader` 核验存在性、精确形状、支持浮点类型（`BF16` / `F16` / `F32`）并计算总字节预算与文件偏移（`WeightPlan`），正确处理 `tie_word_embeddings` 共享而不重复计费。
3. `kvcache.dawn`：固定页大小物理块池（`KvPool`）、序列生命周期（创建、批量/单步追加、重置、释放）、前缀共享（`fork_prefix` 引用计数）以及尾部共享页写时复制（CoW）计划输出（`AppendPlan`）。
4. `chat.dawn`：Qwen2.5 ChatML 与 Llama-3 Instruct 对话模板精确格式化器。
5. `sample.dawn`：确定性 `argmax`（最小下标打破平局）、重复惩罚（Keskar/HuggingFace CTRL 规则）、`temperature` 缩放、`top_k`、`top_p`（nucleus）核采样与确定性 `xorshift64*` PRNG，对空 logits、NaN/Inf 与非法采样参数全量 fail-closed 拒收。
6. `forward.dawn`：权重流式解码（纯位精确解码 `BF16`、`F16` 与 `std/bytes.unpack_floats` 解码 `F32`）、RMSNorm、Half-Split RoPE（标准与 Llama-3 分段频率缩放）、非 2 次幂友好 Causal GQA Attention + 增量 `ForwardCache`、SwiGLU MLP 与 Final Norm / LM Head，输出逐层隐状态快照与最终 logits。
7. `llm.dawn`：高层自回归生成入口（`generate_greedy` 与 `generate_sampled`），串联 `forward` 与 `sample`，处理 EOS 提前停止与最大步数界限。

## 3. 关键设计取舍与契约细节

### 3.1 `config.json` 严格校验边界

- 使用 `json/parser.parse(text, duplicates = Reject)` 拒绝重复键，防止恶意或损坏配置静默覆盖字段。
- 仅接受 `model_type` 为 `"qwen2"` 或 `"llama"`；仅接受 `hidden_act` 为 `"silu"`（缺省按 `"silu"` 处理，其余值明确报 `UnsupportedActivation`）。
- 强制检查：`vocab_size > 0`、`hidden_size > 0`、`intermediate_size > 0`、`num_hidden_layers > 0`、`num_attention_heads > 0`、`num_key_value_heads > 0`、`max_position_embeddings > 0`、`hidden_size % num_attention_heads == 0`、`num_attention_heads % num_key_value_heads == 0`、`head_dim == hidden_size / num_attention_heads` 且 `head_dim % 2 == 0`（Half-Split RoPE 要求偶头维）、`rms_norm_eps` 与 `rope_theta` 必须有限且严格大于 0。
- `qkv_bias` 语义：`Qwen2` 按官方架构恒为 `true`（`q/k/v_proj` 带偏置，`o_proj` 无偏置）；`Llama` 默认为 `false`，若配置显式传入 `attention_bias = true` 则 fail-closed 拒收，避免静默丢弃 `o_proj.bias`。
- `rope_scaling`：缺省或 `null` 或 `rope_type = "default"` 对应 `Standard`；`rope_type = "llama3"`（兼容旧字段名 `"type"`）校验 `factor > 0`、`low_freq_factor > 0`、`high_freq_factor > low_freq_factor` 与 `original_max_position_embeddings > 0`；其余缩放策略明确报 `UnsupportedRopeScaling`。

### 3.2 Safetensors 权重契约与显存预算

- `expected_specs(cfg)` 按固定拓扑顺序产出全部必需权重：
  - `model.embed_tokens.weight`：`[vocab_size, hidden_size]`
  - 第 `l` 层（`0 .. num_hidden_layers - 1`）：`input_layernorm.weight`、`self_attn.{q,k,v}_proj.weight`、（`qkv_bias == true` 时追加 `self_attn.{q,k,v}_proj.bias`）、`self_attn.o_proj.weight`、`post_attention_layernorm.weight`、`mlp.{gate,up,down}_proj.weight`
  - `model.norm.weight`：`[hidden_size]`
  - 当 `tie_word_embeddings == false` 时强制校验 `lm_head.weight`（`[vocab_size, hidden_size]`）；当 `tie_word_embeddings == true` 时将 `lm_head_tensor` 绑定为 `"model.embed_tokens.weight"` 且不在 `total_bytes` 中重复累计。
- 每条 `WeightEntry` 携带绝对 `file_offset = data_offset(sf) + info.data_start` 与 `byte_len`，使后续 GPU 上传器可直接按页或按固定分块通过 `safetensors.read_tensor_chunk` 流式喂入设备显存，无需整文件常驻主机内存。

### 3.3 Paged KV-Cache 块表与写时复制

- `KvPool` 以纯值不可变风格演化，内部维护 `refcounts: List[Int]`、`free_blocks: List[Int]` 与 `sequences: Map[Int, SequenceState]`。
- `fork_prefix(pool, src_seq_id)` 零拷贝共享源序列的整个 `block_table` 并递增所有引用块的 `refcount`。
- `append_tokens(pool, seq_id, n_tokens)` 在追加前先计算总需块数：若当前序列的末尾逻辑块尚未填满（`num_tokens % page_size != 0`）且该物理块 `refcount > 1`，则触发写时复制（CoW），在原子检查空闲块足够后再分配私有替换块、递减旧块引用计数、并经 `AppendPlan.cow_copy = Some(CowCopy { src_block, dst_block })` 通知执行后端拷贝历史页数据；随后分配新跨页块并产出逐 token 的扁平槽位号 `slot = block_id * page_size + (pos % page_size)`，与 N11/N17 契约无缝衔接。
- 空闲块不足时完整回滚、不修改任何序列与引用计数，返回 `Err(OutOfBlocks)`；释放不存在序列返回 `SequenceNotFound`，引用计数防二次释放。

### 3.4 对话模板与确定性采样

- `chat.dawn` 保持零隐藏文案注入：严格按调用者传入的 `List[Message]` 顺序拼接官方控制标记（Qwen2.5 `<|im_start|>{role}\n{content}<|im_end|>\n` + 可选 `<|im_start|>assistant\n`；Llama-3 `<|begin_of_text|>` + `<|start_header_id|>{role}<|end_header_id|>\n\n{content}<|eot_id|>` + 可选 `<|start_header_id|>assistant<|end_header_id|>\n\n`），另提供 `default_qwen25_system()` 供显式选用。
- `sample.dawn` 对所有非有限 logit（NaN 与正负无穷）和空向量严格报错；`argmax` 与候选排序在分值相等时按 token ID 升序打破平局，保证跨后端与跨平台完全确定性；`xorshift64*` 在 `seed == 0` 时自动落到非零常量 `0x9e3779b97f4a7c15`，避免全零吸收态。

### 3.5 纯 Dawn 参考前向引擎

- 权重解码采用 IEEE-754 精确位转换：`BF16`（左移 16 位转 `binary32` 再精确无损映射到 `Float`）、`F16`（含规格化、次正规、正负零、无穷与 NaN 完整处理）与 `F32`（直接走 `std/bytes.unpack_floats`）。
- 全部算术在主机精确 `Float`（IEEE binary64，配合 `std/math` 的跨后端一致 `sqrt`/`exp`/`sin`/`cos`/`pow`）下运行，确保 JVM 与 Native 后端比特级一致，并与 PyTorch F32 参考模型保持极高精度对齐。
- 注意力按 `kv_h = q_h / (hq / hkv)` 索引，原生支持 `7:1`（Qwen2.5-0.5B 的 `14/2`）、`3:1` 等任意整数 GQA 分组比。

## 4. 验证策略

1. **包内内联测试**：覆盖真实 Qwen2.5-0.5B 与 Llama-3.2-1B `config.json` 解析及 8 项以上非法配置负控、`WeightPlan` 全套正负控、`KvPool` 多序列/跨页/CoW 前缀共享/释放/满池负控、对话模板逐字符断言、采样器全分支及确定性种子复现、以及 `forward.dawn` 内存端到端 Prefill 与多步 Decode 一致性（含 `7:1` 非 2 次幂 GQA）。全部测试须在 JVM、Native 与 Native ASan/UBSan/LSan 下无泄漏通过。
2. **PyTorch 真实权重双向对拍**：使用 PyTorch 构造 2 层真实架构的 mini-Qwen2.5（`d_model=56, hq=7, hkv=1, d_head=8, d_ff=128, vocab=64`，含 QKV bias、tied `lm_head`、`BF16` 权重）与 mini-Llama-3（`d_model=64, hq=4, hkv=1, d_head=16, d_ff=128, vocab=64`，无 QKV bias、`llama3` `rope_scaling`、`BF16` 权重），写出 `config.json` 与 `model.safetensors`，由纯 Dawn 原生可执行程序零 Python 加载并运行 Prefill + 16 步自回归贪心解码，核验逐层隐状态 `cos_sim >= 0.99999`、`max_abs_err <= 1e-4` 且 16/16 步生成 Token ID 100% 逐位一致。

## 5. 不做的（理由）

1. **不在本包内耦合 `!Gpu` 或直接调用 Tile IR 核**：模型前端与编排契约必须可在无 GPU 的标准 CI 与 sanitizer 环境下毫秒级自检，GPU 后端执行器留在后续 Stage F1-3 消费本包的 `ModelConfig`、`WeightPlan` 与 `KvPool`。
2. **不在本包内实现 BPE 分词器**：分词器归独立通用包 `packages/bpe`（由平行工作线推进），本包只消费和产出整数 Token ID 序列，保持清晰依赖分层。
3. **不支持多分片 `model.safetensors.index.json` 或量化权重格式（AWQ/GPTQ/GGUF）**：当前目标模型（`Qwen2.5-0.5B` 与 `Llama-3.2-1B`）均为单文件 Safetensors `BF16`/`F16`/`F32` 权重；多分片索引与量化布局留待后续需求明确后再以独立设计扩展。
4. **不在本包内做多线程主机 BLAS 或原生 SIMD 加速**：`forward.dawn` 的职责是可读、确定性、跨后端比特一致的端到端数值神谕与小模型自检，而非替代 GPU 推理内核。
5. **不在 `chat.dawn` 中内置通用 Jinja2 解释器**：通用模板引擎会引入远超需求的复杂度与不确定性，显式枚举并精确对齐目标模型族的官方模板更清晰且更易通过测试锁死。
