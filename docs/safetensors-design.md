# `packages/safetensors` 纯 Dawn 流式读写包设计

> 状态：**current**。本文档定义独立纯 Dawn 包 `packages/safetensors` 的协议子集、失败闭环校验契约、流式零装箱 API、测试策略与不做的边界。

## 1. 背景与定位

在纯 Dawn GPU 推理与微调链路（Wave 1 / F1）中，模型权重（如 `Qwen2.5-0.5B` 与 `Llama-3.2-1B` 的 `.safetensors` 文件）需要不依赖 Python、不依赖 C FFI、不耦合 `!Gpu` 效果地从磁盘按张量或按分块读取原始小端字节，再由上层运行时送入 `gpu.copy_bytes_from_host`。

`packages/safetensors` 仅依赖 `std` 与仓库既有包 `packages/json`（`json3`）：

- 全部文件 I/O 通过 `std/io` 既有 `!Fs` 效果（`file_size`、`read_range`、`write_bytes`）完成，天然兼容 JVM、Native、Native ASan/UBSan/LSan 以及纯内存伪造 `Fs` 处理器测试。
- 复用 `json/parser.parse(..., duplicates = Reject)` 与 `std/bytes.decode_utf8_checked`，不重复造 JSON 或 UTF-8 解析器。
- 打开数 GB 权重文件时仅读取 `8 + header_len` 字节头部元数据，不把整份权重读入内存；读取大张量支持按任意 `[byte_offset, byte_offset + byte_len)` 分块流式读取。

## 2. 协议与数据类型

### 2.1 二进制布局（Safetensors v1）

```text
[0 .. 8)                      u64 little-endian header_len (N)
[8 .. 8 + N)                  UTF-8 JSON header (optionally right-padded with 0x20 to 8-byte alignment)
[8 + N .. file_size)          contiguous little-endian tensor payload bytes
```

### 2.2 支持的 `Dtype`

覆盖官方 Safetensors v1 全部 15 种定长字节类型：

| Dawn 构造器 | 线格式字符串 | 单元素字节数 |
|---|---|---:|
| `BOOL` | `"BOOL"` | 1 |
| `U8` | `"U8"` | 1 |
| `I8` | `"I8"` | 1 |
| `F8_E5M2` | `"F8_E5M2"` | 1 |
| `F8_E4M3` | `"F8_E4M3"` | 1 |
| `I16` | `"I16"` | 2 |
| `U16` | `"U16"` | 2 |
| `F16` | `"F16"` | 2 |
| `BF16` | `"BF16"` | 2 |
| `I32` | `"I32"` | 4 |
| `U32` | `"U32"` | 4 |
| `F32` | `"F32"` | 4 |
| `F64` | `"F64"` | 8 |
| `I64` | `"I64"` | 8 |
| `U64` | `"U64"` | 8 |

## 3. Fail-Closed 安全校验契约

解析入口（`open_file`、`open_file_with_limit`、`parse_bytes`、`parse_bytes_with_limit`）对齐 HuggingFace Rust `safetensors::SafeTensors::deserialize` 的严格失败闭环规则：

1. **最小文件长度**：总长度小于 `8` 字节直接返回 `FileTooSmall`。
2. **头长度防溢出与上限**：8 字节小端 `u64` 最高位为 1（`>= 2^63`）或值为 `0` 返回 `InvalidHeaderLength`；头上限 `max_header_bytes` 默认 `64 MiB`（`67,108,864` 字节），允许调用方调小但硬性禁止配置为 `<= 0` 或高于 `64 MiB`（`InvalidHeaderLimit`）；若 `header_len > max_header_bytes` 返回 `HeaderTooLarge`；以无溢出减法校验 `header_len <= file_size - 8`，否则返回 `InvalidHeaderLength`。
3. **严格 UTF-8 与无重复键 JSON**：头部字节经 `bytes.decode_utf8_checked` 校验（非法字节序列返回 `InvalidUtf8(offset)`），经 `json/parser.parse(text, duplicates = Reject)` 解析（重复键返回 `DuplicateKey(name)`，语法错误返回 `InvalidJson`），顶层必须为 JSON Object（`InvalidHeaderStructure`）。
4. **`__metadata__` 校验**：可选；若出现必须为 JSON Object，且每个键值均须为字符串，否则返回 `InvalidMetadata(key)`。
5. **张量条目与防溢出字节数校验**：每个张量项必须恰好包含 `dtype`、`shape`、`data_offsets` 三个键。`dtype` 必须命中上述 15 种线格式；`shape` 为整数数组且每维 `>= 0`，从左到右使用无溢出乘法 `checked_mul` 累乘元素总数再乘单元素字节数（溢出返回 `ShapeOverflow`）。标量张量 `shape = []` 预期字节数为 `dtype_byte_size`；零元素张量如 `shape = [0, 64]` 预期字节数为 `0`。`data_offsets` 必须为两元整数数组 `[lo, hi]`，满足 `0 <= lo <= hi <= data_len` 且 `hi - lo == expected_bytes`。
6. **严格无重叠无空洞覆盖校验**：按 `(data_start, data_end, name)` 升序遍历所有张量区间并维护游标 `cur = 0`。若 `lo < cur` 返回 `OverlappingOffsets`；若 `lo > cur` 返回 `IncompleteDataCoverage`；遍历结束后若 `cur != data_len` 返回 `IncompleteDataCoverage`。该规则与官方 Rust `safetensors` 完全一致，杜绝数据区隐藏尾部、重叠别名与未声明空洞，同时天然支持零元素张量 `[k, k]`。
7. **分块读取越界与并发截断防护**：`read_tensor_chunk(sf, name, byte_offset, byte_len)` 在发起 `io.read_range` 前以无溢出减法验证 `0 <= byte_offset <= tlen` 且 `0 <= byte_len <= tlen - byte_offset`（否则返回 `ChunkOutOfRange`）；读取后校验实际返回字节数等于 `byte_len`（否则返回 `TruncatedRead`）。

## 4. 模块划分与公开 API

- `safetensors/dtype`：`Dtype`、`dtype_byte_size`、`dtype_to_wire`、`dtype_from_wire`。
- `safetensors/format`：`DEFAULT_MAX_HEADER_BYTES`、`HEADER_SIZE_BYTES`、`SafeErrorKind`、`SafeError`、`error_text`、`TensorInfo`、`TensorData`、`SafeHeader`、`SafeView`、`tensor_byte_len`、`parse_bytes`、`parse_bytes_with_limit`、`view_tensor_names`、`view_tensor_info`、`view_metadata`、`view_data_offset`、`view_tensor_bytes`、`view_tensor_chunk`、`encode`。
- `safetensors/safetensors`：`SafeFile`、`open_file`、`open_file_with_limit`、`parse_bytes`、`tensor_names`、`tensor_info`、`metadata`、`data_offset`、`read_tensor_bytes`、`read_tensor_chunk`、`encode`、`write_file`。

编码器 `encode` 与 `write_file` 对张量名与 `__metadata__` 键均做确定性升序排序，拒绝重复张量名、非法保留名 `"__metadata__"` 与张量字节数不匹配，并在 JSON 头部末尾按官方规范补齐 0 至 7 个 ASCII 空格（`0x20`）使数据区从 8 字节对齐偏移开始。

## 5. 不做的（理由）

- **不支持亚字节实验类型 `F4`、`F6_E2M3`、`F6_E3M2`**：这类实验格式引入按位打包与整除对齐特例，当前 F1/F2 推理与微调均以 `BF16`、`F16`、`F32`、`F8_E4M3`、`I32`、`I64` 为主；待有真实消费需求时再以明确位打包契约扩展，目前遇到未知 dtype 立即 fail-closed 拒收。
- **不引入 `mmap` 或 C FFI 零拷贝指针**：`std/io.read_range` 按块读取已能以纯 Dawn `!Fs` 效果零装箱流式灌入数 GB 权重，且跨 JVM 与 Native（含 ASan/UBSan/LSan）完全安全、无悬空映射与截断 SIGBUS 风险。
- **不在此包内做张量数值反量化、字节序转换或 `!Gpu` 上传**：`packages/safetensors` 职责严格收敛为格式编解码与安全原始字节访问，保持零 `!Gpu` 耦合与最小依赖图。
- **不支持分片索引文件 `model.safetensors.index.json` 自动聚合**：多文件模型清单属于上层模型加载器（F1）语义，不在单文件二进制协议包中耦合目录遍历策略。
