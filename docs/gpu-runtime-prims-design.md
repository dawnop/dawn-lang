# GPU 运行时四项薄原语设计（`device_info`、`kernel_attrs`、`cuEvent` 计时、`copy_bytes`）

> 状态：**current**。本文定义 `std/gpu` 与 `runtime/c/dawn_rt.c` GPU 运行时底座新增的四项薄原语：设备拓扑查询 `device_info`、核函数硬件资源查询 `kernel_attrs`、CUDA 硬件事件计时 `cuEvent` / `time_gpu_ms` 与裸字节带偏移传输 `copy_bytes_from_host` / `copy_bytes_to_host`，为后续声明式 Autotuner、内容寻址 Cubin 缓存与纯 Dawn 权重流式加载提供零装箱、零泄漏、跨后端 fail-closed 的底层能力。

## 1. 背景与定位

现有 `std/gpu` 与 `runtime/c/dawn_rt.c` 仅封装了模块加载、整块显存分配与读写、核发射及上下文同步，缺少四项面向自动调优与大模型权重加载的最小系统原语：

1. 宿主无法在纯 Dawn 内查询当前 GPU 的架构名称、计算能力、SM 数量、L2 缓存大小、总显存与最大共享内存，难以自动构造 `sm_86`/`sm_90`/`sm_100` 汇编目标与冷 L2 刷新尺寸；
2. 宿主无法在不执行核函数的前提下读取驱动编译后的真实硬件属性（`LOCAL_SIZE_BYTES`、`NUM_REGS`、`SHARED_SIZE_BYTES`、`MAX_THREADS_PER_BLOCK`），无法零开销剔除存在本地内存溢出的候选配置；
3. 宿主只能通过 `gpu.sync()` 搭配宿主单调时钟粗略计时，缺少 GPU 硬件事件（`cuEvent`）微秒级无主机抖动计时；
4. `copy_from_host` / `copy_to_host` 经 `List[T]` 逐元素打包编解码，且只能整块传输，无法将 `std/io.read_range` 读出的裸权重字节切片（如 Safetensors BF16/FP8/INT4 张量）零装箱直传至设备缓冲区的指定字节偏移。

本设计严格保持 `effect Gpu` 的既有七项操作不变，零破坏所有外部 `with handle Gpu` 实现（包括解释器与既有测试驱动），并严守 `v0.107.0` 自举种子边界（编译器本体仅注册与发射新原语，绝不自用新原语）。

## 2. 四项原语公开 API 与语义

全部公开类型与函数驻留于 `std/gpu.dawn`，遵循既有 `!io` + `Result[_, ForeignError]` 错误语义：

### 2.1 设备拓扑查询：`device_info`

```dawn
pub type DeviceInfo = {
  name: String,
  cc_major: Int,
  cc_minor: Int,
  sm_count: Int,
  l2_bytes: Int,
  total_mem_bytes: Int,
  max_smem_bytes: Int,
}
derive Show

pub fn arch_name(info: DeviceInfo) -> String
pub fn device_info() -> Result[DeviceInfo, ForeignError] !io
```

- 通过 `cuDeviceGetName`、`cuDeviceGetAttribute`（属性 `75`、`76`、`16`、`38`、`97` 优先且兼容回退 `8`）与 `cuDeviceTotalMem_v2` 查询 0 号设备真实硬件拓扑。
- `arch_name(info)` 返回 `"sm_${info.cc_major}${info.cc_minor}"`（例如 `"sm_86"`、`"sm_90"`、`"sm_100"`）。

### 2.2 核函数硬件资源查询：`kernel_attrs`

```dawn
pub type KernelAttrs = {
  local_size_bytes: Int,
  num_regs: Int,
  shared_size_bytes: Int,
  max_threads_per_block: Int,
}
derive Show

pub fn kernel_attrs(cubin: Bytes, fn_name: String) -> Result[KernelAttrs, ForeignError] !io
```

- 在不发射核函数的前提下，通过 `cuModuleLoadData` 加载 cubin、经 `cuModuleGetFunction` 查找入口名，再调用 `cuFuncGetAttribute` 读取 `LOCAL_SIZE_BYTES`（`3`）、`NUM_REGS`（`4`）、`SHARED_SIZE_BYTES`（`1`）与 `MAX_THREADS_PER_BLOCK`（`0`），随后**无条件调用 `cuModuleUnload` 卸载模块**，确保批量探测数十个候选 cubin 时零模块泄漏。
- 拒绝含 NUL 的函数名（`gpu.bad_kernel_name`）、空 cubin（`gpu.bad_image`）以及需要更新驱动 ABI 的镜像（`gpu.driver_too_old`）；坏 cubin 或未知函数名透传 `cuda.<CUresult>` 错误。

### 2.3 GPU 硬件事件计时：`GpuEvent` 与 `time_gpu_ms`

```dawn
pub opaque type GpuEvent = Int

pub fn event_create() -> Result[GpuEvent, ForeignError] !io
pub fn event_record(ev: GpuEvent) -> Result[Unit, ForeignError] !io
pub fn event_sync(ev: GpuEvent) -> Result[Unit, ForeignError] !io
pub fn event_elapsed_ms(start: GpuEvent, stop: GpuEvent) -> Result[Float, ForeignError] !io
pub fn event_destroy(ev: GpuEvent) -> Result[Unit, ForeignError] !io

pub fn time_gpu_ms[T, !e](body: fn() -> T !e) -> Result[(T, Float), ForeignError] !io !e
```

- 底层动态加载 `cuEventCreate`、`cuEventRecord`（默认流 `NULL`）、`cuEventSynchronize`、`cuEventElapsedTime` 与 `cuEventDestroy_v2`。
- C 运行时维护独立的单调递增正整数事件句柄表（`id -> CUevent`）：调用方无法伪造裸指针，重复销毁或销毁后复用均安全返回 `Err(gpu.no_such_event)`；`dawn_gpu_close_host` 退出上下文前自动销毁所有残余事件并释放句柄表，彻底杜绝句柄与内存泄漏。
- `time_gpu_ms` 通过两层 `bracket` 管理 `start` 与 `stop` 事件：无论 `body()` 正常返回、返回业务错误还是触发异常，两个事件句柄均保证被销毁。

### 2.4 裸字节带偏移零装箱传输：`copy_bytes_from_host` 与 `copy_bytes_to_host`

```dawn
pub fn copy_bytes_from_host[D: HasDtype](
  dst: DeviceBuffer[D],
  dst_byte_offset: Int,
  src: Bytes
) -> Result[Unit, ForeignError] !io

pub fn copy_bytes_to_host[D: HasDtype](
  src: DeviceBuffer[D],
  src_byte_offset: Int,
  byte_len: Int
) -> Result[Bytes, ForeignError] !io
```

- **严格双重越界 fail-closed 校验**：
  1. 在宿主 Dawn 层先按元素格式宽度计算缓冲区总字节数 `total_bytes = len(buf) * element_bytes(D)`，使用防溢出算术检查 `byte_offset < 0`、`byte_len < 0`、`byte_offset > total_bytes` 或 `byte_len > total_bytes - byte_offset`，违规立即返回 `Err(gpu.bad_range)`，不触碰驱动；
  2. 在 `with_gpu_real` 分配（`gpu_alloc` / `gpu_module_global`）与释放（`gpu_free` / `gpu_close_host`）时同步维护 C 侧活跃缓冲区表（`handle -> (devptr, total_bytes)`）；C 层再次复核句柄存在性（未分配、已释放或来自外部句柄返回 `Err(gpu.no_such_buffer)`）与区间边界（违规返回 `Err(gpu.bad_range)`），合法零字节传输安全空操作返回 `Ok`，非空切片直接调用 `cuMemcpyHtoD_v2(devptr + dst_byte_offset, src->p, src->len)` 与 `cuMemcpyDtoH_v2(out, devptr + src_byte_offset, byte_len)` 实现零装箱 DMA 传输。

## 3. 跨后端、无 GPU 与内存安全契约

- **无 GPU 机器（Native）**：`dlopen("libcuda.so.1")` 失败时，所有需驱动的新原语返回 `Err(gpu.no_driver)` 并清空全局状态，ASan/UBSan/LSan 下零内存泄漏；`copy_bytes_*` 的越界检查在进入驱动前即可稳定返回 `Err(gpu.bad_range)`。
- **JVM 后端**：`selfhost/src/jvm/rtclasses.dawn` 为全部返回 `Result` 的新 `gpu_*_host` 原语生成标准 `gpu.unsupported_backend` 拒绝静态方法，句柄表同步原语返回 `Unit`，保持两后端符号契约完全对齐。
- **WASM（`__wasi__`）**：`runtime/c/dawn_rt.c` 的 `#else` 分支为全部新原语提供与既有 GPU 原语一致的 `gpu.unsupported_backend` 拒绝存根。
- **C11 编译 hygiene**：所有新增 C 代码均位于 `DAWN_RT_GPU_BEGIN..END` 连续区间内，严格满足 `-std=c11 -O2 -Wall -Werror`（`gcc` 与 `clang` 零告警）。

## 4. H200 实卡验证数据

在 NVIDIA H200（`sm_90`，`tileiras 13.5.37`）上运行纯 Dawn 原生端到端验证程序，四项原语及安全边界实测结果如下：

1. **`device_info()`**：
   - `name = "NVIDIA H200"`、`cc_major = 9`、`cc_minor = 0`、`arch_name = "sm_90"`、`sm_count = 132`、`l2_bytes = 62,914,560`（60 MiB）、`total_mem_bytes = 150,110,011,392`（141 GB HBM3e）、`max_smem_bytes = 232,448`（227 KiB opt-in 共享内存）。
2. **`kernel_attrs(cubin, fn_name)` 对比 `cuobjdump --dump-resource-usage`**：
   - `vadd_bf16`：`kernel_attrs` 返回 `local_size_bytes = 0`、`num_regs = 11`、`shared_size_bytes = 0`、`max_threads_per_block = 1024`，与 `cuobjdump`（`LOCAL:0`、`REG:11`、`SHARED:0`）逐项一致；
   - `flash_bf16_sm90_d128`：`kernel_attrs` 返回 `local_size_bytes = 0`、`num_regs = 128`、`shared_size_bytes = 114,808`、`max_threads_per_block = 512`（`cuobjdump` 报 `LOCAL:0`、`REG:128`、`SHARED:115,832`，差值 1,024 B 为 Hopper 架构驱动保留共享内存）；
   - 坏函数名返回 `cuda.CUDA_ERROR_NOT_FOUND`，坏 cubin 返回 `cuda.*`，空 cubin 返回 `gpu.bad_image`，含 NUL 名称返回 `gpu.bad_kernel_name`；连续探测 200 次结果恒定、零模块泄漏。
3. **`cuEvent` 与 `time_gpu_ms`**：
   - 64 MiB BF16 `vadd_bf16`（262,144 tile blocks）经 `time_gpu_ms` 实测 `0.1712 ms`（`171.2 us`），底层 `event_elapsed_ms` 实测 `0.1687 ms`（`168.7 us`）；
   - 重复销毁与销毁后复用均返回 `gpu.no_such_event`；经 `bracket` 在内层返回 `Err` 的路径下循环 100 次无句柄泄漏。
4. **`copy_bytes_from_host` 与 `copy_bytes_to_host`**：
   - 将 256 字节 BF16 输入按 3 段非均匀偏移切片（`0..64`、`64..192`、`192..256`）及尾部零长切片（`256..256`）直接拷贝至 GPU，发射 `vadd_bf16` 后经整块与子区间 `copy_bytes_to_host` 读回，与期望 BF16 和逐字节完全一致；
   - 64 MiB 原始 BF16 字节（16 x 4 MiB 切片）流式 HtoD 实测 `5.17` 至 `5.27 ms`（有效吞吐 `12.72` 至 `12.97 GB/s`）；
   - 全部 6 项负控（负偏移、超长读写返回 `gpu.bad_range`，释放后读写返回 `gpu.no_such_buffer`）全部硬性 fail-closed。
5. **无 GPU fail-closed 与内存/编译安全**：
   - 拦截 `dlopen("libcuda*")` 模拟无驱动主机，在 ASan + UBSan + LSan（`detect_leaks=1`）下全部驱动原语均安全返回 `gpu.no_driver`、越界检查先于驱动返回 `gpu.bad_range`，零泄漏零未定义行为；
   - `./scripts/native-asan-tests.sh std` 全量 293/293 测试在原生 ASan + UBSan + LSan 下通过；
   - `runtime/c/dawn_rt.c` 在 `gcc` 与 `clang` 的 `-std=c11 -O2 -Wall -Werror` 下均零告警编译通过。

## 5. 不做的与理由

- **不修改 `effect Gpu` 的既有七项操作**：全仓存在四处外部 `with handle Gpu`（`tileinterp` 与多个历史测试驱动）；将四项硬件原语作为 `std/gpu` 的 `!io` 函数实现可实现零破坏接入，且允许调用方在 `with_gpu_real` 启动前即完成 `device_info()` 与 `kernel_attrs()` 探测。
- **不引入非默认 CUDA Stream 或 CUDA Graph**：Stream 与 Graph 属于后续 N22 推理发射墙里程碑；当前所有核发射与事件计时统一工作在默认流 `NULL`，保持上下文语义极简且无跨流竞态。
- **不在 `std/gpu` 内置磁盘缓存或 Autotuner**：Cubin 磁盘缓存与搜索策略属于独立的 `packages/tileauto`，避免把 `sha2`/`json`/`tileir` 依赖拖入标准库。
- **不新增多卡设备索引选择参数**：当前运行时为单上下文 0 号设备模型（配合 `CUDA_VISIBLE_DEVICES` 选卡）；多卡选择与 NCCL 集合通信留待单卡旗舰闭环之后的 M4 阶段。
