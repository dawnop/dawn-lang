# CI 预算观测读取设计

> Status: **current**

观测以原始 run 为独立样本，attempt 为执行批次。读取固定窗口内每个
attempt 的详情和全部 jobs 页，保存原始响应及分页计数；依据执行时间和
步骤身份识别继承记录，即使 job ID 改变也不重复计费。负时间、步骤与
job 时钟矛盾属于数据质量错误，保留原值并隔离，不修正为零或取绝对值。

成功、失败、取消未执行、取消已执行、跳过和右截尾分别记录。仅完整成功、
身份一致的批次进入整轮成功统计；局部成功仍可进入各 job 分布。未执行任何 step 的
取消 job 若因 API 占位时间戳在两秒时钟容差（`CLOCK_TOLERANCE`）内出现非正耗时，
且终态不晚于截止时刻，归为 `cancelled_unexecuted`（保留原始时间戳不修补）；
超出两秒或已执行 step 的负时长仍归为数据质量错误。按事件、
实际镜像及版本、步骤摘要和源码输入身份分组，首轮与重跑分列。步骤摘要
不证明源码、缓存或硬件相同，未知身份不能借用已有形态。

输出执行 D 和总工作量 W、调度等待 Q 和 attempt 墙钟 S、累计 span，
各自保留 P50、nearest-rank P95 和最大值。兼容字段只包含有效首轮成功
记录；审计重新从原始记录构建统计，拒绝缺少可核验时间的旧报告。声明、
950 秒约束、timeout 和工作流步骤均保持现状，真实预算超限继续报红。

步骤包络检查容许两秒取整差异。API 的终态更新可能晚于末步骤，原始滞后
另列保留；超过 300 秒报数据质量错误。本次普通滞后最大 173 秒，已知
68 条异常为 3601 至 3603 秒，不擅自减去一小时。未知镜像也报错。

镜像头优先从每个 attempt 的日志压缩包批量读取，按日志中的完整 job 名称
匹配原始记录，保留压缩包摘要与读取计数。日志包未就绪时才逐 job 回退；
不按文件名猜身份，不在不同 job 或 attempt 间借用镜像。此策略避免两周
main 窗口的 1377 次逐 job 日志请求挤占默认令牌配额，不改变工作流。

Each `_gh` operation allows at most three subprocess attempts, with the existing
5 and 10 second backoffs. JSON API calls and the default nightly collector keep a
30 second per-call timeout and a 60 second total deadline (including backoff): a
later attempt receives only the remaining time, and a backoff that would exhaust it
ends the operation. The release observation reader (`native-seed-observations.py`)
passes a dedicated 120 second per-call / 375 second total budget (`3 * 120 + 5 + 10`,
fitting three full attempts) for attempt log archives and per-job log fallbacks only;
JSON calls and nightly runs keep 30 / 60 seconds unchanged. Proxy environment
variables are inherited by `gh` according to its own documentation instead of being
stripped, while redacted failure diagnostics still omit proxy URLs and stderr bodies.
Measured archive downloads on a slower path (run `48380232779` attempt 1,
1,060,404 bytes: 7.5 s with proxy vs 19.9 s direct; run `48378056776` attempt 1,
318,704 bytes: 4.5 to 4.6 s with proxy vs 10.0 to 10.7 s direct) motivate the
release-reader budget. These limits bound one API operation, not the entire
collection window.

Every failed attempt immediately emits a `gh failure: ` JSON record to stderr
with `endpoint`, `attempt` (one based), `error_class` and `redacted: true`.
Query values and raw response bodies, headers, partial output and exception
details are omitted. The existing nightly capture retains these records in
`budgets.txt` or `totals.txt`, including failures followed by a successful retry.
Exhausted retries, deadlines and non-retryable refusals still raise an error;
an unread run or jobs response cannot produce an empty successful report, even
with `--allow-empty` or `--quality-warnings`. The existing archive-to-job log
fallback remains available. No retry count or statistical threshold changes,
and these bounds do not fix the upstream HTTP 502 cause (Refs #742).

The existing `budget-observations` job limit remains 30 minutes. The completed
[2026-12-10 nightly run](https://github.com/dawnop/dawn-lang/actions/runs/48636571031)
spent 511 seconds in that job, leaving 1,289 seconds of headroom. Four 60 second
operations would consume 240 seconds of that headroom, without raising the job
limit. This is a capacity check against an observed run, not a worst-case bound
on every request or archive fallback in a full window. The offline selftest
uses a simulated clock, so timeout coverage adds no network waits to CI.

## 预算告警的排查顺序与归因边界

本节是读取现有观测的方法和截至 2026-12-11 的证据快照；后续取数建议属于
**proposed**，不表示 P5 已实施或观察窗口已完成。Refs #742；Refs #274。
一次告警应依次回答：是否读全、时间是否可信、执行是否变贵、等待是否变长。
前一项没有答案时，后一项只能记录为开放问题。

### 先辨认采集缺口，再隔离时钟异常

[#742 最新 nightly 评论](https://github.com/dawnop/dawn-lang/issues/742#issuecomment-7488421666)
引用的是 [12-07 nightly](https://github.com/dawnop/dawn-lang/actions/runs/47863592492)
读取 run `46793220725` 的 attempt 1 jobs 第 1 页，三次尝试后仍 HTTP 502。
同次原始日志还显示七日预算读取在 run `47150989825` 的同类端点失败。
这是两个采集操作失败，不能当作两个零成本 run，也不能当作 D/W 增长。
保留 endpoint、attempt、失败分类及已读分页计数；未取得的页不能补成空页。
有界调用与失败尝试记录只改善失败的可解释性，502 的上游原因仍开放。

[最新完成的 12-10 nightly 原始日志](https://github.com/dawnop/dawn-lang/actions/runs/48636571031/job/149474454464)
已读到七日的 9 个原始 run / 9 个 attempt，十四日的 29 / 29，分页计数通过；
两次 CI 采集分别读了 9 / 29 个日志包，均无逐 job 回退。
这证明本次采集完成，不能倒推 12-07 当时也读全，更不能由 workflow 绿色推断
预算合格：预算与 totals 步骤本来就允许告警后继续，totals 也可能因样本不足不判。
读取失败、数据质量 warning、预算拒绝行与“不判定”应分别记录。

本次七日和十四日读取各隔离同一条 `negative_duration`，不是两次独立异常。
[原始 job](https://github.com/dawnop/dawn-lang/actions/runs/48362243683/job/148527471523)
`test / mutant-shards-complete` 的状态为 cancelled，开始于
`2026-12-09T17:51:17Z`，结束于 `17:51:16Z`，原始 D 为 **-1 s**，steps 为空。
保留这些原值并排除该记录；不得改成 0 或 1 s，也不把它解释成实际负计费。
负 Q、step 越出 job 包络、成功记录末步骤与终态相差超过 300 s 等错误同理处理；
两秒取整容差不是修正负时长的许可。旧的一小时异常不能直接套用到这一条。

### 在相同口径下看 D/W，再看 Q/S

各量由保留的原始时间重建，统计使用中位数、nearest-rank P95 和最大值。
读取实现为 [gate_observation_data.py](../scripts/gate_observation_data.py)：

| 量 | 口径 | 能回答的问题与限制 |
| --- | --- | --- |
| D | 有效 job 的 `completed_at - started_at` | 含 setup、准备与收尾的执行包络；不能直接等同于编译或测试主体耗时。 |
| W | 完整批次中预期成功 jobs 的 D 之和 | job-seconds；局部成功不能补成完整 W，失败与已执行取消的工作量另列。 |
| Q | `started_at - created_at`，逐 job 统计 | 从 job 创建到开始的等待；依赖、并发限制及 runner 等待的细分原因仍需证据。 |
| S | 批次最后一个有效计入工作的 job 终态减 `run_started_at` | attempt 墙钟；并行 D 与 Q 重叠，不能把其分位数相加得到 S。 |
| span | 同一末端减原始 run 的 `created_at` | 累计跨度；重跑前的间隔使它可远大于重跑自身的 S。 |

先按事件、首轮/重跑、job 名称、run 文本摘要、实际镜像与版本、源码输入分组。
“同为 59 jobs”只证明集合相同，不能证明 steps、输入、缓存状态或硬件相同。
严格身份组只有一个样本时就报告 n=1，不借其它组凑成可判的分布。
源码不同但步骤相同的跨提交对照须显式标明输入差异，只用于提出下一步检查。

下表取自上述 12-10 原始日志中七日预算读取，均为 main push 的首轮记录；
D/Q 的 n 是成功 job 数，W/S 的 n 是完整批次数，**不是同一分母**。

| 量 | n | P50 (s) | P95 (s) | max (s) |
| --- | --- | --- | --- | --- |
| D | 376 | 467.5 | 738 | 991 |
| W | 2 | 27,608 | 27,933 | 27,933 |
| Q | 376 | 445 | 2,453 | 2,864 |
| S | 2 | 1,872.5 | 1,873 | 1,873 |

另有失败 4 条、已执行取消 78 条、未执行取消 72 条、时钟异常 1 条。
失败与已执行取消分别消耗 1,801 / 27,737 job-seconds；它们没有进入完整成功 W。
Q 的 P95 来自所有成功 job，S 只取两个完整批次，故 `2,453 > 1,873` 并不矛盾。
等待确实占有可观的观测时间，但这些跨身份汇总还不能定位具体调度瓶颈。

### 当前可以下的结论与后续取证

[同一 nightly 的 totals 表](https://github.com/dawnop/dawn-lang/actions/runs/48636571031/job/149474454464)
以 `2026-12-03T20:16Z .. 2026-12-10T20:16Z` 为本周，前七日为上周。
本周 9 pushes 中 2 个完整成功，上周 20 中 20 个；59-job 集合内分别为 2 / 18 个，
总成功 job-seconds 中位数为 **27,624 / 27,528 s，约 +0.35%**。
两周 measured / declared 中位数均为 0.67。该表按全部成功 jobs 求和，
应与预算读取的预期 jobs W 分开标注，不能把 27,624 和 27,608 混为同一统计。
本次两轮差额分别为 `secrets` 的 15 / 16 s；该 job 未列入预算读取的预期集合。
现有判据要求两侧各至少 10 个成功 push；本周不够，不能据此宣称增长已消失或
预算已经健康。该 job 集合也不是 native 窗口形态摘要。

[#274 最新评论](https://github.com/dawnop/dawn-lang/issues/274#issuecomment-7599025817)
仍有两项执行告警：`tree-policy` 的有效 D 最大 991 s，声明 950 s，差 41 s；
`java-target-classpath` 最大 854 s，声明 590 s，差 264 s。
这两项是观测执行包络超过声明的事实，HTTP 502 与上述 -1 s 记录都不能解释它们。

对照本周两个完整成功 push 的原始 jobs 与各自日志头，可以进一步缩小问题。
前者提交 `51b12f872`，后者 `59a727a28`，均为首轮；以下两行在各自两次执行中
run 文本摘要相同，实际镜像也均为 `ubuntu-24.04 / 20261129.29.1`。

| job / 步骤摘要 | 前者 D / Q (s) | 后者 D / Q (s) | 原始 jobs 与日志 |
| --- | --- | --- | --- |
| tree-policy / `fc19fc76631e816b` | 991 / 4 | 980 / 4 | [前者](https://github.com/dawnop/dawn-lang/actions/runs/48355580867/job/148488484322)、[后者](https://github.com/dawnop/dawn-lang/actions/runs/48402092741/job/148654404829) |
| java-target-classpath / `d101a0c9473c7483` | 519 / 1,006 | 854 / 1,007 | [前者](https://github.com/dawnop/dawn-lang/actions/runs/48355580867/job/148488485660)、[后者](https://github.com/dawnop/dawn-lang/actions/runs/48402092741/job/148654406923) |

`java-target-classpath` 的这一次 D 增量为 335 s，Q 仅差 1 s，不能归因于
Q 增长。步骤时间中，`check and doc target Java classpaths` 为 184 → 279 s，
`native seed transition and builder receipt controls` 为 151 → 343 s。
`tree-policy` 两次最大的步骤则都是 `the gate map still describes this tree`，
651 / 635 s，其次是 mutation anchor preflight，268 / 273 s。
这些步骤是下一次只读分析的落点；现有证据没有把其内部耗时分解为具体根因。
这组对照只有两个不同源码输入，缓存状态与硬件等价性也未证明，因此只能说明
这两次执行发生了什么，不能代替同身份分布的增长判定或认定某次为离群值。

后续只读取证应保存固定 UTC 起止、每页 `total_count` 与原始响应、各 attempt
详情、日志包摘要、源码输入和步骤摘要。先离线重建并核对继承/重跑与时钟分类，
再在相同身份组内比较 D/Q 与 W/S；只在步骤证据支持时指出增长来自哪里。
Q 增大而可比 D/W 稳定时，优先调查等待；D/W 也增大时，分别量出执行与等待的
贡献。若发现具体可修缺陷，记录触发条件、原始证据与影响，停止在此文档范围，
修复另行审查。

## 不做及原因

- 不据采集失败、隔离记录或不足样本生成新预算；未知值不能充当测量值。
- 不拆 shards、不改声明、timeout、jobs/steps、steps lock、启动器或选择器；
  当前交付仅补归因方法，P5 的实施仍未交付。
- 不改构建输入、tile inputs 或 native 控制记录，不触发新的发布/资格运行；
  本节不是新的运行样本，也不签署观察窗口完成。
- 不把混合身份的周表当作因果证明；502 根因、两个超限 job 的步骤归因与
  Q 的具体等待来源，证据不足的部分继续开放。
