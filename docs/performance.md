# AgentQ 性能事实

本文件是 `CLAUDE.md`「改这个服务端要知道的性能事实」一节的拆分，内容逐字未变
（2026-10-08 拆分）。改热点路径前先读这里。

---

<!-- toc -->
- 改这个服务端要知道的性能事实
- 附：早期摘要
<!-- /toc -->



## 改这个服务端要知道的性能事实

本机一次 fork+exec 约 15ms，而 `status` 要调几十个子进程——**执行时间基本由
子进程数量决定**，不是由计算量决定。改热点路径前先数子进程：

```sh
# 用 shim 记录所有子进程调用
mkdir -p /tmp/shim && for c in stat jq mktemp perl find grep awk tail tr base64 date ps; do
  printf '#!/bin/sh\necho "%s" >> /tmp/shim/log\nexec "%s" "$@"\n' "$c" "$(command -v $c)" > /tmp/shim/$c
  chmod +x /tmp/shim/$c
done
: > /tmp/shim/log
PATH="/tmp/shim:$PATH" /path/to/agentq-server status >/dev/null
sort /tmp/shim/log | uniq -c | sort -rn
```

一个真实例子：身份读取原先每次都先试 GNU `stat -c`（BSD 上必然失败）再退回
`stat -f`，一次 `status` 里 48 次 stat 有 24 次是白费的。改成进程内探测一次
flavor 后，子进程 65→43，`status` 约 2100ms→1760ms。

注意：`detect_stat_flavor` 这类缓存**必须在父 shell 里调用**。`$(...)` 开子
shell，在命令替换内部设置的全局变量传不回来——缓存会静默失效。

**实测补充（2026-09-21，真实 Windows 主机）：jq 调用数随累积的元数据文件线性增长。**
该机 Pueue 保留全部历史，`data/agentq-requests/` 有 272 个 record、`.tombstones/` 29 个、
`data/agentq-cancellations/` 3 个，`pueue status --json` 为 1523282 字节。用 shim 计数
（shim 指向 chocolatey 的真 jq `lib/jq/tools/jq.exe`，不是那层 .NET 壳）：

| 命令 | jq 调用 | 耗时 |
| --- | ---: | ---: |
| `status` | 1930 | 114s |
| `doctor` | 1930 | 114s |
| `lookup` | 1397 | 87s |
| `logs` | 1673 | 109s |

代码路径（读代码得出，未逐项单独测量）：`prepare_request_metadata_files` →
`load_request_records` / `load_cancellation_markers` 各自遍历目录下**每个** `*.json`，
每文件走一遍路径守卫 + `validate_task_id_precision_in_file`，再由**一次**聚合 jq
处理全部记录（逐条 jq 的形态在 2026-09-30 已折叠；此处原先写的是
`request_record_is_valid`——那个函数只被单条读调用、2026-10-22 已并入共享守卫并删除）。这些校验是完整性防御，不是可省的冗余——**所以这里不要为了提速而顺手改**：
`agentq-server` 是无类型 shell，本仓的 smoke 抓不到行为回归，而这条路径正好是安全
相关的。要优化就得先把行为钉死（针对该函数写针对性测试或真机验证），再动。

**这条路径现在有针对性检查了：`smoke/18-record-metadata-contract`（37 例；2026-10-11 新增 `symrecord` 后自 27 例增长——此处原文停在 27，是同款计数漂移，2026-10-13 更正）。**
它是在**改之前**先写的，并且先证明了自己能红——跳过 crash-window repair 的变体、
去掉 filename↔`request_id` 绑定的变体都被它抓住。**2026-09-30 已按这条纪律完成
一次优化**：折叠三处逐条重复的 jq，每 record 的 jq 调用 **4.05 → 1.05**
（N=40 时 169 → 49），墙钟 −37%，`status`/`doctor` 输出逐字节不变。

**2026-10-04 折叠了最后一处逐条 jq：`repair_removed_request_records`。**
它**每条命令都跑**（`acquire_operation_lock → ensure_request_record_layout →
migrate_removed_request_records → repair`），此前对**每个** `*.json` 调一次
`read_request_record_state_and_body`（内部一次 jq），而它**只需要找出
`state == removed` 的记录**去归档——其余状态一概不看。现在改成**一次**聚合 jq
（`request_removed_records_filter`），**逐条套用 `request_record_filter`**（它
**接受** `removed`，见 `PLAN.md` A23 那段——不能复用 `load_request_records` 的过滤器，
那会把 crash-window 状态从「归档」变成致命 `exit 2`），只输出 `removed` 记录的
`id`+正文。**任何失败都回退到原来的逐文件循环**：聚合 jq 丢掉了 per-file 的
`:1` 行号与路径归属，**无法逐字节复现** jq 自己的 parse error，而 `smoke/18` 的
`compare_case` 逐字节 diff stderr——所以回退是**保真的唯一手段**，不是可选优化。

**子进程计数（shim 实测，`status`）**：

| records | base jq / 总 | folded jq / 总 |
| ---: | ---: | ---: |
| 0 | 5 / 42 | 5 / 42 |
| 40 | 63 / 152 | 24 / 113 |
| 80 | 119 / 260 | 40 / 181 |

**每 record 恰好省 1 次 jq、1 个子进程，N=0 时零成本**。按本机单价（fork+exec
约 18ms）折合每 record 约 −20ms；生产规模（该机 272 条 record）单这一处约 −5 秒。

**这次折叠踩到一个 bash 语义陷阱，已写进检查**：`output=$(…) 2>/dev/null`
**不抑制**命令替换里命令的 stderr——重定向绑在**赋值**上、不在替换上。第一版就是
这么写的，于是快路径的聚合 jq 把 parse error 漏到 stderr，每条坏记录打印**两遍**。
而 `smoke/18` 的 `compare_case` 在默认运行里 base 与 variant 是**同一份资产**、
只 diff 两侧，**确定性的重复行两侧相同、它看不见**——我最初「以
`AGENTQ_SMOKE_SERVER=<folded>` 跑 `smoke/18` 全绿」因此是**假绿**，真正抓住它的是
**把 base 换成 pre-fold 版本**做对照（那一刻报 6 处 `stderr differs`）。修法是给
快路径的整个子 shell 加花括号 `{ …; } 2>/dev/null`。并新增第 27 例
`assert_jq_diagnostics`（每条坏记录的 jq 诊断**恰好 1 条**），它在**默认运行**下
就能红。**教训**：`AGENTQ_SMOKE_SERVER=<改后的同一份资产>` 与默认运行等价，
证明不了任何东西；变体模式的意义在于 base 与 variant **不同**。

改这条路径时先跑 `smoke/18`，它比整套 smoke 更贴近这里的行为。

**2026-10-04 又折叠了三处同类热点：`wait` 恢复与 `cancel` 重放的逐条 jq。**
折叠 `repair` 后用 jq-shim 把**全部命令**在 N=272 上重新计数，发现它们虽不在
`status` 热路径上，却在**阻塞式**的 `wait`（任务已从 Pueue 消失）与**取消重放**
（`cancel`）上每次仍对每个文件各起一个 jq：

| 路径（N=272 rec + 58 tomb） | 折叠前 jq | 折叠后 jq |
| --- | ---: | ---: |
| `status` / `doctor` | 251 | 8 |
| `wait`（任务消失） | 892 | 9 |
| `cancel` 重放（无匹配，最坏） | 339 | 10 |
| `lookup` / `logs` / `remove` / `wait`（普通） | — | 各 1 |

**至此 N=272 上全部命令的 jq 调用都是 O(1)**，不再随记录数增长。三处都用 A25 的
**快路径 + 保真回退**模式（新增 `request_records_states_filter`、
`request_tombstones_states_filter`、`request_instance_probe_filter` 三个聚合过滤器）。

**第三处（`task_instance_created_at_is_recorded`）的语义与前两处不同，是它必须单独
设计的原因**：原循环**吞掉**畸形文件（`2>/dev/null || continue`）继续扫描、**不是
fail-closed**，也不做逐文件路径守卫。所以它的聚合过滤器**必须容忍**畸形文件
（整次 slurp 失败即回退，由回退里的 `|| continue` 复现 skip 行为）——**不能**套用
fail-closed 的记录过滤器，那会把「跳过畸形文件」变成「拒绝整个重放」。且原循环
**先扫记录再扫墓碑**（记录命中即 `return 0`、从不读墓碑），故快路径把两个列表分开扫。

**验证**：三处各自与 pre-fold HEAD 做**逐字节**对照（stderr + stdout + 退出码），
覆盖命中记录/命中墓碑/无匹配/畸形文件回退/文件名与 id 不符/多墓碑取首个匹配，
全部 IDENTICAL。变异 `MR1`/`MR2`/`MR3`（三处快路径各弄坏一处）被 `smoke/26` 抓住
（7/3/7 处红），`M3a`/`M3b`（实例探测恒真/恒假）被 `smoke/03` 抓住。

**折叠后 jq 不再是热点，但别被首次运行的总子进程数吓到（2026-10-04 实测）。**
在 N=272 rec + 58 tomb 上量 `status` 的**全**子进程数：**首次运行 522**（278 stat /
120 jq / **58 perl**），**稳态 44**（2 perl / 8 jq）。差的是 **28 条 `removed` 记录
被归档进墓碑**——每条 2 次 `durable_sync_file`（perl，本机每次约 50ms）+ 若干 stat，
是**一次性**成本；第二次、第三次跑都是 44。所以「`status` 变慢了」的排查要**先跑第二遍**
再计时，否则量到的是 crash-window 归档的成本，不是常态。剩下 26 次 `stat -f %d:%i`
是 `make_temporary_file`/`install_temporary_file` 的 inode 身份/TOCTOU 守卫——
**不要为提速删掉**（省 4 个子进程、换掉一条安全属性，上面已记过两次）。

同一台机器上 `logs`/`status` 达到分钟级是这个规模因子的结果，不是卡死——排查时先数
元数据文件，再怀疑死锁。

**实测补充二（2026-09-24，同一台 Windows 主机）：取锁在昂贵准备工作之**前**，
锁把扫描串行化了。** 调用链是 `status_with_operation_lock` → `with_operation_lock status`
→ **先** `acquire_operation_lock`，**拿到锁之后**才执行 `status()`，而
`compact_status` 里的 `prepare_request_metadata_files`（遍历 273 条 record、
每条多次 jq）在**锁内**。所以 N 个并发 `status` **不是**「各自先扫描再排队」，
而是**在锁内串行做 N 次全量扫描**——后果同样是分钟级，但**锁是有效**的，
是它把扫描排成了队。（我一度把顺序写反并据此怀疑锁没起作用，已更正；
`doctor` 同形。）

> **2026-10-23 更正：上面这一条是 2026-09-24 的实现，已经不成立。** 0.1.11 的
> 「读免锁」把 `status`/`logs`/`doctor` 的派发从 `*_with_operation_lock` 改到了
> `*_with_read_lock`（`agentq-server` 的 dispatch；`status_with_read_lock` 的函数体
> 依次是 `ensure_not_in_maintenance` → `recover_stale_operation_lock_for_read` →
> `migrate_removed_request_records` → `status "$@"`，**全程不取操作锁**）。所以：
> ① 那句「调用链是 `status_with_operation_lock`」现在对 `status` 不成立——那个函数
> 已无调用者（2026-10-23 作为死代码删除）；② 「N 个并发 `status` 在锁内串行做
> N 次全量扫描」**方向反了**：现在并发 `status` 不排队，是**同时**各跑一次全量
> 扫描；③ 「锁把扫描排成了队」这个结论对 `status`/`doctor` 不再适用（对 `submit`/
> `lookup`/`cancel`/`wait`/`remove` 这些写路径仍然成立，它们仍走
> `with_operation_lock`）。**原条目保留**，因为它记录的「取锁发生在 `status()` 之前」
> 这个读码结论对当时代码是对的，且是那次排查的转折点。
>
> **这一段的代价没有被重新测量过**：免锁之后并发读是并行还是互相拖慢、N 次全量
> 扫描在同一台慢机上会不会互相争 IO，都**没有实测数据**。上面「分钟级」的规模因子
> 仍然有效（它来自元数据条数），但「并发时被锁串行化」这层保护没有了，**不要**
> 据此推断并发读现在是安全的或更快的。

**实测补充三（2026-09-24，同上）：Windows 上每次嵌套 `powershell.exe` 约 12 秒，
而锁恢复路径每次重试都要起一个。** `process_identity_state` 的 windows 分支
**每次调用都 spawn 一个嵌套 `powershell.exe`** 去查进程身份；`acquire_operation_lock`
在**每一次**重试里都经 `process_is_confirmed_dead` 调它。该机实测裸
`powershell.exe -NoProfile -NonInteractive -Command 'exit 0'` **12.9s**，而
`uname -s` 只要 **3.2s**——**成本在 PowerShell 自身启动，不在脚本**（脚本经 stdin
13.1s、作参数 11.2s，差别在噪声内）。所以 `lock_acquire_attempts=30` 在最坏情况下
仅锁循环就是**数分钟**。**这是设计上的乘数，不是缺陷**：30 次 × 12s ≈ 6 分钟，
再加上元数据扫描。排查该机的"卡住"时先量这个，再怀疑死锁。

**实测补充四（2026-09-25，同上主机）：`status` 从 114s 变成 5m47s，原因是 jq 走了 chocolatey 的 .NET 壳，不是代码变慢。**
对照实验（**同一命令、同样 1930 次 jq 调用**，只换 PATH 上的 jq）：

| jq 实现 | 端到端 | 单次调用 |
| --- | ---: | ---: |
| 真 jq（`chocolatey/lib/jq/tools/jq.exe`，985KB） | **1m51s** | 23ms |
| chocolatey 壳（`chocolatey/bin/jq`，392KB .NET wrapper） | **5m47s** | 167ms |

**3.1 倍端到端、7.1 倍单次**，全部来自那层 .NET 包装。上面记的 114s 是**准确**的——那次用 shim 指向真 jq；默认 PATH 上解析到的是壳，所以按默认环境实测会得到 5:47。**排查该机「变慢了」时先看 `command -v jq` 解析到哪个**，再看元数据规模。修法是让真 jq 在 PATH 上先于壳（升级后实测 1m17s）。

**实测补充五（2026-09-29，本机沙箱 macOS 15.7.7 / bash 3.2.57）：jq 整数精度探测曾按子 shell 重复执行，
每条 record 多付一次。** `jq_preserves_integer_digits()` 用 shell 变量缓存探测结果，但服务端**从子 shell 里调用它**
（`load_request_records` 的 `{ …; } | jq` 管道左侧、以及多处 `$( )`），而子 shell 里赋的变量**传不回父 shell**——
这是本仓记过三次的 `$( )` 陷阱的**第四次**（管道形式）。修法是在 `ensure_runtime_dependencies()` 里、
**任何子 shell 存在之前**顶层调用一次（子 shell 继承父变量）。**实测**（各 3 次中位数）：

| records | 改前 | 改后 | 提升 |
| ---: | ---: | ---: | ---: |
| 0 | 1836ms | 1545ms | 16% |
| 10 | 3872ms | 2734ms | 29% |
| 20 | 5744ms | 4181ms | 27% |
| 40 | 9714ms | **6685ms** | **31%** |

jq 调用数（3 records）**28 → 19**，其中精度探测 **10 → 1**。**每条 record 的边际成本约 195ms，优化后约 130ms。**
**本机原语单价**（20 次中位数，改热点前先看这个）：裸 fork+exec **17.9ms**、`stat` 20.0ms、
`mktemp` 18.6ms、`jq -c` 22.1ms、**perl fsync（`durable_sync_file`）50.1ms**。
空库 `status` 的 43 个子进程 ≈ 1.2s，**执行时间基本就是子进程数量 × 18ms**，不是计算量。

**同一次测量里两处「看起来该改但其实不该改」的地方**（记录以免下次重复劳动）：
① **34 行相邻重复的校验调用**（`require_runtime_temporary_file` 连续 2–4 次等）是 bash **内建**、不产生子进程——
实测删掉 25 行后计时**无可测差异**（1822ms vs 1913ms，噪声内）、输出逐字节相同，**不必动**。
② **`load_request_records` 对同一条 record 校验两遍**（逐条 `jq -ce` + 聚合 `jq -cse`），确实是每 record 2 次 jq，
但两处规则**不等价**——逐条版多接受 `state == "removed"`，聚合版会拒绝它。删任何一个都**改变行为**，
而这是安全路径，**不要为提速顺手改**。

**2026-10-11 折叠了逐文件重复的路径守卫（jq 已非热点之后剩下的最大头）。**
折叠 A25/A26 之后，N=272 上的 **jq 调用已是 O(1)**（shim 实测 `status` 的子进程总数
**恒为 45**、与记录数无关），但 `status` 的墙钟仍随记录数增长（本机中位 **1.3s@N=0 →
6.7s@N=272**）。用 jq 时间戳桩测**调用之间的空隙**：9 次 jq 之间服务端**空转 7.5s**，
三段 gap 各自对应一个**逐文件 bash 守卫循环**（`repair` 快路径 / `load_request_records` /
`load_cancellation_markers`）。**根因**：`request_metadata_file_is_safe` 内部调
`path_chain_is_safe`，后者**逐级 `[ -L ]` 遍历整条路径链**，而 `load_request_records`
对**同一路径**在**相邻位置**调它 **4 次**（`request_record_path_guards_or_fail` 同样 4 次），
两次之间无任何状态变化。**实测**：272 文件跑 4 次守卫 **1040ms**、1 次 **263ms**；
生产者循环 **1696ms → 1083ms**；`status` 端到端 **6168ms → 4493ms**（交替 5 次中位），
输出**逐字节相同**。修法是保留**探针前 1 + 后 1**（探针读文本、守卫读身份，这一对夹住
TOCTOU 窗口），删掉中间多余的同调用。

**别把这个和下面那条「34 行相邻重复、删掉无可测差异、不必动」混为一谈**：那条说的是
`require_runtime_temporary_file`（纯 bash 内建、不遍历路径链）；**这一处的守卫每次走
完整条路径链，成本结构不同**，故先例不适用。判据是**实测**，不是「都是相邻重复」。

**同日又折叠了两处「独立但冗余」的路径链遍历**：`load_request_records` 与
`load_cancellation_markers` 的循环各自先单独调一次 `path_chain_is_safe`，而紧随其后的
`request_metadata_file_is_safe` 内部会**再走同一条链、同一个路径**（它的第一步就是
`path_chain_is_safe "$metadata_path"`）。实测（272 条记录）保留 **724ms**、去掉 **510ms**；
删的是独立那次、守卫仍在，故符号链接仍被拒（`symrecord` 场景实测 rc=2）。**这一处无需
新用例**——上一段补的 `symrecord` 正是为「守卫被删」而写，已覆盖。

**改动前必须先补锁**：现有 `smoke/18` **抓不到**守卫被删——实测把 `load_request_records`
里**全部**守卫删掉的变体仍跑出 `cases=27` 全绿，因为**没有任何用例种子化符号链接记录**。
故先加 `symrecord` 用例（记录本身是指向目录外文件的符号链接 → 必须退 2
`invalid AgentQ request record path`），并**先证明它能红**（删光三处记录路径守卫的变体报
`symrecord: exit code differs (baseline 2, variant 0)`），再改代码。

**2026-10-11 再折一处孪生：墓碑批量守卫 `request_tombstone_path_guards_or_fail`。**
上面两轮只碰了**记录**侧的孪生（`request_record_path_guards_or_fail` 由 4 守卫折到 2），
而**墓碑**侧的同名孪生（供 `wait` 的 reconcile 扫描逐墓碑调用）**仍是 4 守卫**——正是本仓
反复纠正的「同一机制抄在两处、只修一处」形态。实测（58 个墓碑、8 层真实路径）：4 守卫
**305ms** → 1 守卫 **94ms**，每次 `wait` 恢复扫描省 **约 211ms**。修法与记录侧逐字相同：
保留**探针前 1 + 后 1**，删掉探针前多余的两份同调用。**逐字节对照**（pre-fold HEAD vs
折叠后，四个场景：匹配墓碑 / 不匹配墓碑 / 畸形墓碑 / 符号链接墓碑）stdout+stderr+退出码
**全部 IDENTICAL**。

**这一处**有**独立的回归锁**，与记录侧不同：`smoke/26` 新增 `w2b`（墓碑本身是指向目录外
文件的符号链接 → 必须退 2 + `invalid AgentQ request tombstone path` +
`reason=protocol_error`）。**先证明能红再改**：把 `request_tombstone_path_guards_or_fail`
里**全部**墓碑路径守卫删掉的变体报 `w2b: expected exit 2, got 5`（3 处失败）；而记录侧的
`symrecord` **抓不到它**——它只种子化记录符号链接，墓碑扫描根本没跑到。折叠后 `w2b` 全绿。

**同日评估后否掉的一处（`load_cancellation_markers` 的标记循环）——不是遗漏，是实测
无可测差异。** 该循环里 `cancellation_marker_is_valid` 内部本身就跑 `守卫→探针→守卫`（见该函数体内联的两处 `request_metadata_file_is_safe`），所以循环体里那对**外部**守卫看似冗余。但两点使它**不该动**：
① **不可观测**——实测把这对守卫**连同** `cancellation_marker_is_valid` 内的守卫**全部**
删掉（`nogrdC` 变体），`status` 仍退 1、stderr 仍打 `invalid AgentQ cancellation marker
path`，因为循环体自己那两行 `[ -f ] && [ ! -L ]` **独立**拦住了符号链接 marker；也就是
说**没有任何 marker 形态能把「守卫在不在」区分出来**，写不出能红的用例。② **收益可忽略**——
marker 实测 0–3 个（本机沙箱 0 个），即使折叠也只有毫秒级。故按本仓「无可测差异就不动」
的先例（`require_runtime_temporary_file` 那条）**保持原样**，并如实记下否掉的理由，以免
将来被当成漏折。

**探针超时 `AGENTQ_PLATFORM_PROBE_TIMEOUT`（默认 30s）在这类机器上偏紧**：同一次
`status` 期间若主机被别的负载压住（实测我自己的孤儿把该机推到 **load=42**），
探针会被拖过 30s 预算并报 `remote platform/protocol probe timed out`，看起来像
客户端缺陷。**机器空闲时同一探针只要 2 秒**（实测，两种探针各两轮）。所以见到这个
超时时先看目标机负载，再怀疑探针。

## 附：早期摘要（原 `docs/PLAN.md` 第七节「性能事实」，保留原文）

### 性能事实（改热点路径前先读）

`status` 要调几十个子进程，执行时间基本由**子进程数量**决定。本机一次
fork+exec 约 15ms。

**但这条路径不要为了提速而顺手改**：`prepare_request_metadata_files` →
`load_request_records` / `load_cancellation_markers` 会遍历每个 `*.json`，每文件走
路径守卫与精度探针，再交给一次聚合 jq。这些校验是**完整性防御**，不是可省的冗余。
`agentq-server` 是无类型 shell，本仓 smoke 抓不到行为回归，而这条路径正好是
安全相关的。要优化就得**先把行为钉死**（写针对性测试或真机验证），再动。

**2026-09-30 已按这条纪律做了一次，并且坐实了「smoke 抓不到行为回归」不是空话。**
实测到一个**跳过 crash-window repair 扫描**的变体（约 1.9× 加速）会让合法的
crash-window record **永远无法自愈**，却跑出 `17 ran 0 failed` 全绿；另一个去掉
filename↔`request_id` 绑定的变体**静默接受**错配记录，同样全绿。所以顺序是
**先写能红的 `smoke/18-record-metadata-contract`（21 例），再改扫描代码**。
改动内容：折叠三处逐条重复的 jq（每 record **4.05 → 1.05** 次，N=40 时 167 → 47），
外加 `set_current_process_lock_metadata` 的幂等缓存（`status`/`doctor` 2→1、
`lookup` 7→1 次身份解析）。`status`/`doctor` 在真实任务下输出**逐字节相同**。
**没有做的**（连同理由）：合并三遍扫描为一遍（会改变 pass 2 归档与 pass 3 的
可观察顺序，且 pass 1 在锁外、pass 2/3 在锁内）；折叠 `repair` 整轮（它是
crash-window 自愈的承重路径）；动 26 个 `stat`（TOCTOU 守卫）；结果缓存（无失效机制）。
**其中「折叠 `repair` 整轮」后来做了**——见 `PLAN.md` A25/A26（2026-10-04）：在
`smoke/18`/`26`/`27` 把行为钉死之后，`repair` 与 `wait`/`cancel` 恢复路径的逐条 jq
已折叠成单次聚合，回退路径保真；上面「不折叠」是 2026-09-30 当时的判断，不是长期边界。

实测规模因子（2026-09-21，真实 Windows 主机）：272 个 record + 29 个 tombstone
+ 3 个 marker → `status` 1930 次 jq 调用 / 114s。`logs`/`status` 到分钟级是这个
规模因子的结果，不是卡死——**排查时先数元数据文件，再怀疑死锁**。

---
---

## 2026-11-14：并发读的代价（文档里一直是「未测」）与 Windows 的「每条记录一次 cat」

**① 免锁之后的并发读：不是串行，是按子进程并行。** 0.1.11 把 `status`/`logs`/`doctor`
从操作锁里摘出来之后，这段代价一直没被重新测量（上一节末尾的「更正」明写了这一点）。
沙箱实测（macOS 15.7.7，bash 3.2，80 条 record，`status --summary`）：

| 形态 | 墙钟 |
| --- | ---: |
| 单次 | 4.25s |
| 串行 3 次 | 13.39s |
| 并发 3 次 | **5.72s**（≈ 一次的量） |
| 并发 6 次 | **6.47s** |

结论：读路径之间**没有互相串行化**（否则并发 3 次应≈13.4s）。并发到 6 时只从 5.72s
长到 6.47s，说明开始有一点 IO/CPU 争用，但**没有悬崖**。所以在同一台机器上并发
`status` 是安全的（不会互相把对方拖到串行），但并发数越大，总吞吐增长越平缓。

**② Windows 主机上真正的单价是「进程启动」，不是「记录数」。** 在专用 Windows 测试机
（286 条 record，`jq` 解析到 chocolatey 的 392KB .NET 壳）分段计时：

| 命令 | 墙钟 |
| --- | ---: |
| `bash -lc 'exit 0'`（**一次进程启动**） | **296ms** |
| `pueue log --json 306`（Pueue 自己） | 314ms |
| `agentq status --summary` | 22.0s |
| `agentq lookup <id>` | 13.2s |
| `agentq logs 306 --tail 5` | **70.0s** |

`logs` 比它调用的 `pueue log` 慢 **223 倍**，而裸 Pueue 只要 0.3 秒——所以那条
「`logs` 超过 120 秒」不是死锁、也不是日志太大（该任务日志极短），而是**这条主机上
一次进程启动就要 0.3 秒**，而服务端在这条路径上按**每条 record 一次 `cat`** 地起进程。
本机（macOS）同一条路径一次 `cat` 约 18ms，所以同样的记录数在这里只要几秒——
**这台机器的放大系数约 17 倍**，这就是同一版本在两处表现差两个数量级的原因。
处置建议（操作层，不是代码）：让 `jq` 解析到真 `jq` 而不是 .NET 壳（上一节已量化
7.1 倍），并接受「元数据多时 Windows 读取路径以分钟计」这一规模事实。

**③ 一个被实测证伪的优化方向（不要再试）**：`load_request_records` 的主循环里
`record=$(cat -- "$record_path" 2>/dev/null)` 每记录起一个 `cat`，是这台机器上最大
的单类子进程（macOS 上 80 条记录 → 80 次 `cat`，其余子进程合计 22 次）。把它换成
bash 内建 `record=$(<"$record_path")` 看起来是显然的一步，但**不成立**：
`$(<file)` 读失败时 bash 自己打印 `<name>: <path>: No such file or directory`，
而这行**无法用重定向抑制**（实测：`x=$(<"$f") 2>/dev/null` 与不加 2>/dev/null
的 stderr 逐字节相同）。`load_request_records` 的两个调用点
（`load_request_records > "$request_records_file"` 与 `records=$(load_request_records)`）
都**没有**丢弃 stderr，所以这个替换会把 2026-10-23 修掉的「成功调用上带无关噪音」
缺陷原样带回来。**要折叠这条路径，只能走 A25/A26 已经用过的形态：快路径（守卫全用
bash 内建、一次聚合 jq 直接读多个文件）+ 任何失败都回退到原逐文件循环保真**；
在那之前，这条仍是「已知热点、有明确修法、未实施」。**（2026-11-14 稍后按这个形态实施过，**已撤回**——见下一节。③ 保留原样，因为「`$(<file)` 不行」这个结论仍然成立。）**


---

## 2026-11-14/15：快路径实施过、又撤回了——以及为什么「读后复查」挡不住它

上一节 ③ 说的形态（一次批量 `cat` + 保真回退）确实做出来了，在两台机器上都量到了收益，
然后**撤回**。这段留在这里，是因为它比「做了」更有价值：它是一条**在 bash 3.2 与
Windows Git Bash 上不可修复**的窗口。

**补一条真机观测（2026-11-15；另一台 Windows 10 主机上部署了服务端，不是只在开发机上量）**：那台机
286 条 request record，本仓 0.1.30 POSIX 客户端经真实 ssh 跑 `status --summary` 用 **30 s**、
`logs 306 --tail 5` 用 **77 s**，而同一时刻 macOS 沙箱 201 条记录一次 `status` 是 **13.9 s**。
数字同向、量级差 2–5 倍，与「该机每次协议读 30–78 秒」的旧观察吻合；仍未做因果定位
（进程启动成本、jq 调用次数、NTFS 读放大的份额没拆开）。

**收益是真的，而且 Windows 上大得多。** 用只跑 `load_request_records` 的函数级夹具，
200 条记录：

| 主机 | 逐文件循环 | 批量读 |
| --- | ---: | ---: |
| macOS 15.7.7 / bash 3.2 | 3.3 s | 1.5 s（约 2 倍） |
| Windows 10 + Git Bash / bash 5.2 | **6.2 s** | **0.86 s（约 7 倍）** |

Windows 的 6.2 秒对得上那台机器「每次协议读 30–78 秒」的旧观察：那里一次进程启动约
300ms，逐文件循环等于每条记录一次。**所以这条优化值得做**，只是不能用下面这个形态。

**那扇窗：换掉、读、再换回。** 记录目录在「守卫之后、读取之前」被换成指向外部目录的
符号链接，读到外部内容，然后在任何读后检查跑之前换回。实测（macOS 与 Windows 都做了）：

- 只验叶子 → 返回外部内容；
- 读后把父目录整条链再走一遍 → **仍然**返回外部内容（换回之后它就是干净的）；
- 把目录用 `cd -P` 解析成真实路径再读 → **仍然**返回外部内容：解析出来的还是**同一个名字**，
  换链照样生效。

**为什么在这两个运行时上堵不上**：

- `exec {fd}<dir` 变量描述符在 bash 3.2 上不存在（macOS 的 `/bin/sh` 就是 3.2）；
- 固定编号 `exec 3<dir` 在 macOS 上打开目录后 `/dev/fd/3/name` 不可用（Not a directory），
  在 Windows Git Bash 上可用但**不锚定目录**——换链之后 `/dev/fd/3/r1.json` 读到的就是
  outside 里的内容；
- 按 inode 读（`find -inum`）每读一条要起一个进程，200 条又回到 200 次进程启动，
  收益归零。

**结论**：想保留这 7 倍，必须换掉运行时的最低要求（bash ≥ 4.1 的 fd 变量，且 `cat` 能
`/dev/fd/N/name`），或者把记录先读进第三方不可达的私有位置再校验。两者都远超一次读路径
优化的范围，所以这条改动**没有留下**：`main` 保持 0.1.30 的字节，实现与两次修复的三个
提交（`dda1e9d` / `ae24d4b` / `bd88b2d`）已在 2026-11-15 连同承载它们的分支与 reflog
一并删除，**不可再找回**。要重做，按上面这一段描述自己重新实现。

**这不是「回退到更安全」**：换链窗口在 0.1.30 的逐文件循环里**同样存在**（实测两版都
返回了外部内容），只是它影响一条记录而不是整批。撤回是回到既有的边界，不是把风险清零。

**一条方法论**：任何「先读、后复查」的防护，对「换掉—读—换回」都是无解的——复查看到的
永远是换回之后的状态。这类防护只能写进「读取目标本身不可被第三方掉包」的形态里。

## 2026-11-27 复审测到的三个未改项

一次全维度复审（12 个审计面 + 4 个 codex worker）在热路径上留下了三条**测到但没改**的
事实。它们不是缺陷的猜测，是实测数字；改它们要么是契约决策、要么是超出一次优化的范围，
所以记在这里而不是动代码。

**① `logs` 已加字节上限，但窗口以内的量仍是文件大小的常数倍。** 50 MiB 单行日志在
0.1.53 之前峰值 RSS 420 MiB、临时副本合计约 8 倍文件大小；现在 16 MiB 以上的窗口直接按
`6/unavailable` 拒绝（`agentq_log_window_limit_bytes`），所以**峰值被钉在 16 MiB 量级**。
窗口以内仍走「整个窗口作为一个 JSON 字符串」的形态，那是响应的定义，不是可优化项。

**② request record 只在归档时删除，没有保留期。** 实测 100 条 × 100 KB 记录时
`status --summary` 17.2 s，并且每条读命令会扫 **3–4 次**同一批记录。也就是说增长是
**双重**的：条数无界 × 每条命令扫描遍数。缓解手段目前是运维层面的（对不再需要的任务执行
`remove`，它会连 record 一起归档），**没有**自动过期。刻意不加自动过期：record 是
`request_id → task_id` 的唯一映射，删早了会让「同一 request ID 重发」变成重复入队。
真要加，需要先定「多久之后的 record 允许丢弃」这个契约问题。

**③ `lookup`/`remove` 与 `wait`/`logs`/`status --task` 对同一状态给两个码。** 当一条
`accepted` 记录的 `task_created_at` 与该数字 id 当前可见的任务不一致（id 回收、元数据从
备份恢复、或植入记录）时，`wait`/`logs`/`status --task` 答 `6/unavailable`「无法给出可信
答案」，而 `lookup`/`remove` 答 `2/protocol_error`——后者在契约里意味着「改参数」。
把 `lookup` 改成 `6` 是一次**契约变更**（调用方会开始看到一个新的码），所以留给下一次
有意的破坏性变更一起做，不夹带在优化里。**已完成（0.1.61）**：`lookup`/`remove` 现在与
另外三条命令一样答 `6/unavailable` 并带 `{"state":"unavailable"}` 体；`removing` 记录的
同类情形在 0.1.63 收尾——背景收敛不再把 6 折成 2，改为跳过该记录。

## 2026-12-02：Windows 客户端的 `AGENTQ_ASKPASS` 启动探测

0.1.59 给 Windows 客户端加了 `AGENTQ_ASKPASS` 的可启动性探测（`Resolve-CredentialSource`），
用来消除「POSIX 本地拒绝 / Windows 放行到 ssh」的分歧（见 `verification-status.md`）。
它复用 `Resolve-SshPath` 对 `AGENTQ_SSH` 的既有探针形态，所以**性能画像也相同**：

- **只在配置了 `AGENTQ_ASKPASS` 时才跑**。默认的密钥认证路径不付任何代价。
- 探测是**一次真实启动**：无害 prompt 参数、三流重定向、stdin 为关闭的管道、10 秒预算、超时即 Kill。
- 在本机实测（macOS + pwsh 7）：基线 `status` 约 2.7–4.1 s，配了 askpass 后约 4.3–6.1 s，
  **额外 1–3 秒**，其中大部分是探针里那次进程启动，少数是 pwsh 自身的启动抖动。
- 边界实测：一个 `cat > /dev/null` 形状（读 stdin 到 EOF）的 askpass **不会被误拒**（关闭的
  stdin 管道立即给 EOF，这正是 `AGENTQ_SSH` 探针当初踩过的坑）；一个 `sleep 300` 的 askpass
  在 10 秒预算内被 Kill 并退 2，不会挂住调用方。

**为什么接受这个代价**：不加探测时两端给不同答案（POSIX `2`、Windows `255`，后者已经 dial 了
ssh），违反 `CLAUDE.md` 的「两份客户端同一答案」。与 `AGENTQ_SSH` 探测相比，这是同一个数量级、
同一个形状的成本；而它只在用户明确启用密码认证时才发生。
