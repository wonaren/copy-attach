# CopyAttach 验证与验收

**验证看检查结果，验收看用户能否完成指定动作。** 例如，队列显示「已选」证明了入队状态。要判断跳过第二条是否成功，还要在目标应用里看到第一、三条，确认第二条未送出，并核对 HUD 和事件监听已清理。

[Lauren Tan 的演讲原文](https://ai.engineer/talks/O_zcc6Xl12g-all-code-is-slop-except-mine#verification)把代码结构、静态检查、运行时验证放在文字提醒和人工评审之前。文中 70% 是一位工程师的经验。CopyAttach 要节省的是反复找入口、重复跑同一轮检查和让人从日志猜结果的时间。

## 一次任务怎么做

1. **先定边界。** 用一句话写起点、动作、预期和不能破坏的行为。修复先用同一操作复现，保留失败输出。新功能记录原有行为。不要为每次任务另建文档。
2. **查一行。** `plan` 只读，按功能名或文件名查 [功能地图](feature-map.md)。功能的套件、证据类型、最低重复轮数和验收目标由 [`verification-profiles.json`](verification-profiles.json) 机器读取。重名时列候选。改动跨多个功能时逐一看受影响的路径，相同范围、同一轮改动可共用一份收据，分别核对结果。
3. **开发时只跑相关检查。** 修复先让最小回归失败再通过。交付时用功能名或范围执行一次。脚本把输出留在本地，失败停在第一项，终端只显示摘要和日志末尾。
4. **核对用户结果。** 依据主张和功能地图选择真实操作，检查前后差异、负例和副作用。材料不足就补缺项。满足标准立即停止。结论冲突再设计对照实验。

```bash
bash scripts/verify.sh plan
bash scripts/verify.sh plan 粘贴队列
bash scripts/verify.sh plan PasteQueueManager.swift
bash scripts/verify.sh tools --claim "工作区变化后拒绝复用旧收据"
```

## 选多深

| 范围 | 最低等级 | 自动检查和需要额外核对的内容 |
|---|---|---|
| `docs` | E0 | 纯文档、规则文字、CHANGELOG 只跑静态检查。改脚本选 tools |
| `tools` | E1 | 静态检查、注入违规自测、验证 CLI 与 SQLite 备份回归。触及实际套件行为还要做相应实测 |
| `rust` | E1 | 纯逻辑跑静态检查、Clippy、默认 Rust 测试。要声明用户行为变化就查对应功能 |
| `db` | E2 | 软删除和撤销、数据套件。迁移另核对旧库副本升级前后行数、状态、可搜索性 |
| `capture` | E2 | 数据套件和 log。图片、忽略规则、自写抑制需单独走真实路径 |
| `ffi` | E2 | 编译签名、隔离实例启动与实际调用 log。改业务语义还要覆盖对应功能 |
| `preview` | E3 | 预览会话测试、UI 套件、screenshot、perf、vmmap。核对实际显示和前后内存 |
| `ui` | E3 | UI 套件、screenshot、log、perf。粘贴、队列、拖拽、槽位看真实目标应用。备份导入导出看设置页和恢复后的数据 |
| `update` | E3 | 更新说明测试、screenshot、install-log。安装验证使用可丢弃 App 副本 |
| 推送 / 发布 | 独立流程 | `bash check_push.sh`、正式签名和 [压测计划](stress-test-plan.md) P1 + P3 |

E2/E3 都包含 Rust 检查。运行 GUI 的套件前构建当前 App。以 `bash scripts/verify.sh plan 范围` 查看实际命令，定义在 `scripts/verify.py`。CI lint 跑验证工具回归、静态检查自测和 `verify.sh rust`，与两个架构的构建并行排队，三者都通过才发布。推送脚本也调用 rust。两者都不代替 GUI 实测。

`tools` 范围还会穷举粘贴队列的抽象状态，检查队列唯一性、顺序、终止状态和事件监听器生命周期。它是状态模型证据，不能代替真实 App 路径。支持场景的 UI 套件会读取功能配置中的 `scenario`，只运行对应的搜索、收藏、预览、队列或弹窗段落。尚未自动化的功能明确标成 `manual`，不会伪装成已覆盖。

用户可见的状态机也可以用 pstack 的 `statechart` 技能建模：TLA+ 规则和用户语言视图放在 `docs/statecharts/<功能>/`，生成的 Mermaid 状态图和报告放在 `docs/statecharts/rendered/<功能>/`，用来对照截图和录屏。用 `/statechart` 或 `bash scripts/statechart.sh` 运行，见 [状态图说明](statecharts/README.md)。它检查模型规则，不能代替真实 App 路径。

## 续跑和验收

以修改队列跳过为例，先跑 `bash scripts/verify.sh 粘贴队列 --claim "按 ⇧⌘V 跳过第二条，目标应用只收到第一、三条"`。未提供 `--with-suites` 时不会运行真实路径套件。它会构建 App 并提示缺项。按输出把收据所在目录赋给 `D`，取证放在该目录或临时目录，避免证据本身改变工作区。

```bash
bash scripts/verify.sh check "$D"
bash scripts/verify.sh append "$D" --with-suites
bash scripts/proof_capture.sh "$D" target --npcua
bash scripts/proof_text.sh "$D" log /tmp/copyattach_debug.log
bash scripts/proof_text.sh "$D" perf /tmp/perf-analyze.txt
bash scripts/verify.sh append "$D" screenshot="$D/target.png" log="$D/log.txt" perf="$D/perf.txt"
```

- `check` 只读。首次运行也可直接传 `--with-suites` 和多个 `--record label=路径`。需要打开 App 弹窗的实机套件经 `npcua` 在 `cua_agent` 副会话运行（默认开启 PiP），不干扰主用户窗口画面、实例与剪贴板；套件会先调 `npcua_driver.py ensure` 自动静默拉起 daemon，若刚重启或副会话锁屏需在 `/Users/wonaren/XCCCC/vs/npcua-rs` 执行 `./target/release/npcua --config config/local.json session up`。纯 Rust/CLI/静态检查直接本机运行，不依赖 `npcua`。
- `append` 仅补一次尚未执行的套件或新增材料，不重跑已通过步骤。同一标签不能覆盖，多个样本另取名称。证据会复制进收据。截图和视频必须由 `proof_capture.sh` 生成同名 sidecar，文本证据必须由 `proof_text.sh` 加入本次 Verification nonce。截图按 MIME 检查，日志要求非空文本，perf 检查仪表输出与 VALID，vmmap 检查 Writable regions。sidecar 能证明材料属于本次收据，仍不能替代对画面内容的人工判断。
- 缺项返回 **3**，按提示继续。**1** 表示失败，先读对应日志。**2** 表示用法错误。**0** 对验证命令表示范围内检查与材料齐全，仍需核对主张。只读计划成功也返回 0。
- `check`、`append`、`accept` 复核 HEAD、工作区差异、非忽略的未跟踪文件、日志与材料的 SHA-256。构建过 App 时还核对主程序与 dylib。变化后旧收据只代表历史状态。忽略文件、系统权限和外部环境需另核对。旧版收据缺少步骤日志哈希，仍可阅读，不能续跑。
- `accept` 仅在 COMPLETE 后记录执行者核对过的两条不同观察，之后收据只读。必须填写实际命令、观察和重复轮数，轮数不能低于功能配置。若没有前后对照，保留「未验收」并说明缺口。

```bash
bash scripts/verify.sh accept "$D" \
  --before-command "$BEFORE_COMMAND" \
  --before-observation "$BEFORE_OBSERVATION" \
  --after-command "$AFTER_COMMAND" \
  --after-observation "$AFTER_OBSERVATION" \
  --rounds 8
```

## 哪些证据可信

- 并发、竞态和地图中要求重复的路径至少 8 轮，写失败次数和总次数。检查无事件前先做正对照。例如真实拖拽读 `Apple CFPasteboard drag`。手工构造的 provider、Swift 替身、UI 套件里相邻功能的通过都不能外推。
- 用 `bash scripts/proof_capture.sh "$D" target`（默认 `--npcua`）直接从 `cua_agent` 副会话无干扰取证；仅在确需捕获指定窗口 ID 时传第三个参数。涉及顺序和闪烁用录屏。用 `proof_text.sh` 包装日志、perf 和 vmmap，保留 nonce 与源文件哈希。日志仅保留相关片段，避免记录真实用户数据。用日志标记结束，避免反复建连干扰内存观测。
- 写库实测先用 SQLite 在线备份并核对行数。压测复用 `scripts/stress/common.sh` 的 `backup_real_db` 和 `copy_db_into_scratch`，任一步失败立即退出。只改隔离副本，详见[专项规则](constraints.md)。不要对真实历史执行删除、清空、导入或迁移实验。
- 性能仪表 VALID 只说明测量可用。还要检查 [预算及基线](../perf/BASELINE.md) 中对应路径的样本量、p95 与改动前后变化，未采到和超预算都不能算达标。内存按 `vmmap -summary` 的 written、resident、swapped_out 比较。

## 交付和下一次纠正

交付只列主张、前后实际观察和命令、`proof/…/manifest.md`、剩余缺口。收据记录每步耗时，默认只保存在本机。复盘时看同一改动重复执行了哪些步骤、哪些问题仍需人工发现，并跟踪用户关心的延迟、内存和回归。耗时和输入字节数不能直接换算为节省的 token。

| 反复纠正 | 固化位置 |
|---|---|
| 真实库误删、备份两次读数失败却报告成功 | `checked_backup` 校验 SQLite 结果、数字行数及源目标，`scripts/test_verify.py` 用临时库做正反测试 |
| 误把替身或相邻测试当成修复 | 功能地图区分已有覆盖和待核对行为，验收对照单独登记，结果仍由执行者判断 |
| 更新说明测试拦截了错误端点 | `scripts/check_update_notes.sh` 拦截 releases.atom，仅作 E1 |
| 两个 Once 争抢后端单例 | `src/tests/mod.rs` 共享守卫，`scripts/stress/race_suite.sh` 多轮重复 |
| 工作区变化或证据丢失后仍复用旧结论 | `recheck` 和 CLI 反例测试，CI 回归 |

新增纠正先改结构或加最小反例，删除错误范例。新增静态检查同时给 `bash scripts/guardrails.sh --selftest` 加违规样本。新功能在地图加一行，G015 会检查字段、名称和范围。仅在现有命令无法表达新验证路径时才扩展工具。
