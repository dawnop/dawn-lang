# CI 预算观测读取设计

> Status: **current**

观测以原始 run 为独立样本，attempt 为执行批次。读取固定窗口内每个
attempt 的详情和全部 jobs 页，保存原始响应及分页计数；依据执行时间和
步骤身份识别继承记录，即使 job ID 改变也不重复计费。负时间、步骤与
job 时钟矛盾属于数据质量错误，保留原值并隔离，不修正为零或取绝对值。

成功、失败、取消未执行、取消已执行、跳过和右截尾分别记录。仅完整成功、
身份一致的批次进入整轮成功统计；局部成功仍可进入各 job 分布。按事件、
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
5 and 10 second backoffs. Each subprocess has a 30 second timeout. A monotonic
60 second deadline covers the whole operation, including backoff; a later
attempt receives only the remaining time, and a backoff that would exhaust it
ends the operation. These limits also apply to binary log archives. They bound
one API operation, not the entire collection window.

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
