# 验证与验收体系

来源：Lauren Tan《All Code Is Slop (Except Mine)》的「逆信任金字塔」「纠正 → 检查」与「可检查的证据」。落到 CopyAttach 的现有工具上。

一句话：验证不再靠每次临场深挖。能机器判定的做成检查（0 token）；需要真实路径的做成固定证据；模型只做判断、设计对照实验、读收据。

## 1. 逆信任金字塔

| 层 | 本仓库的载体 | 成本 | 执行时机 |
|---|---|---|---|
| 结构约束 / 静态检查（最宽、最便宜） | `scripts/guardrails.sh`、`cargo clippy --all-targets -- -D warnings`、`check_push.sh` 的版本 / CHANGELOG 门禁 | 秒级，0 token | 每次改动 |
| 单元 / 回归测试 | `cargo test`、`scripts/check_preview_session.sh`、`scripts/check_update_notes.sh` | 分钟级 | 每次改代码 |
| 真实路径证据 | `scripts/stress/*`（隔离实例 + `COPYATTACH_DATA_DIR` + 日志标记 + `scripts/stress/invariants.py`）、`perf/collect.sh` + `perf/analyze.py`、`vmmap`、cua-driver | 分钟~小时 | 按变更类型 |
| 文字规则与人评审（最窄、最贵） | `CLAUDE.md` 的散文规则、设计判断、视觉 / 交互主观项 | 最贵 | 只做无法机检的 |

- 能在上一层抓住的，绝不留给下一层。
- 新增规则先问「能不能写成检查」：能进 `scripts/guardrails.sh` 或回归测试的，不留在文字里。
- 可机检项的说明放在检查的失败信息里（`guardrails.sh` 的 `fail` 输出），`CLAUDE.md` 只留指针和无法机检的判断。
- 旧例子会被照抄（code is memory）：废弃写法直接删除，不留注释版或「已弃用」分支。

## 2. 主张分级

| 主张 | 已有证据 | 只能这么说 |
|---|---|---|
| 假设 | 只读了代码，没有运行 | 「我认为 / 推测 / 尚未实测」 |
| 已实现 | E0 + E1 通过，但没走真实路径 | 「已实现，未实测」 |
| 已实测 | 达到该变更类型的最低证据等级，证据可复查 | 「已修复 / 已验证」+ 证据块 |

- 只有「已实测」有资格说「已修复 / 已确认 / 原因就是 X」。
- 证据必须来自真实调用路径：替身、手写样本、脱离调用链的函数不算。
- 先证明观测手段有效，再采信它给出的「没有」。
- 改动前失败、改动后成功，两次都在真实场景里观察到；做不到就写「尚未实测」。
- 并发 / 竞态至少连跑 8 次并看失败率，单次全绿不能收尾。
- 观测动作不能改变被测对象：数据隔离只用 `COPYATTACH_DATA_DIR`，不覆盖 `HOME`；用日志标记判定结束，不用轮询建连之类的副作用探询。
- 任何会写库的实测前先备份真实库并核对行数一致（命令见 `CLAUDE.md`「推导不等于验证」）。

## 3. 证据等级

| 等级 | 内容 | 产物 |
|---|---|---|
| E0 静态 | `bash scripts/guardrails.sh`、`cargo clippy --all-targets -- -D warnings`、编译通过 | 退出码 + 日志 |
| E1 测试 | 目标单测 + 相关回归（`cargo test`、Swift 检查脚本） | 测试输出 |
| E2 真实路径 | 真实调用链：隔离实例 / `COPYATTACH_DATA_DIR` / 日志标记 / SQL 不变量对账 | 日志片段、`invariants.py` 输出、SQL 对账 |
| E3 可观察证据 | GUI 截图 / 录屏、perf 仪表（必须 VALID）、`vmmap` 检查点、前后对比 | `proof/` 下的 png / mp4 / md / log |

注意：
- `perf/analyze.py` 的 9 条门禁只证明「仪表有效」（VALID），不证明性能达标；性能验收要对照 `perf/BASELINE.md` 的同场景数字，或给出改动前后的对比数字。
- `ui_suite.sh` 自身不产出截图 / 录屏（其 cua-driver 调用均为 `include_screenshot:false`）。E3 的视觉证据用 `scripts/proof_capture.sh`（`screencapture` 包装，可指定 `window_id`）或带截图的 cua-driver 调用，存入 `proof/` 目录并在证据块里引用路径；录屏目前手工 `screencapture -v`。
- `scripts/check_preview_session.sh` 与 `scripts/check_update_notes.sh` 是替身 / 拦截测试（前者 stub FFI，后者 URLProtocol 拦截 `releases.atom`），只能算 E1，不能替代真实链路证据。

## 4. 变更类型 → 最低证据（验收标准）

| 改动 | 最低 | 必跑 / 必产出 |
|---|---|---|
| 纯文档、CHANGELOG | E0 | `bash scripts/guardrails.sh`；`bash scripts/verify.sh docs --claim "..."` |
| 纯 Rust 逻辑（单测可覆盖） | E1 | 目标单测 + `cargo test` + clippy + guardrails；`bash scripts/verify.sh rust --claim "..."` |
| 捕获链路（monitor / 去重 / 忽略规则 / 图片捕获） | E2 | `bash scripts/verify.sh capture --claim "..." --with-suites --record log=<log>`：跑 `data_suite`，log 需覆盖真实粘贴板样本 / 日志标记；data_suite 只覆盖文本捕获，图片 / 忽略规则 / 自写抑制必须另附真实证据 |
| DB schema / 迁移 / 软删除 / 撤销 | E2（先备份真实库） | `bash scripts/verify.sh db --claim "..." --with-suites`：跑 `rust_suite` + `data_suite`；真实库副本迁移 + 行数核对另附 |
| 备份导出 / 恢复 | E3（含 DB 侧单测） | `cargo test` 的 `src/tests/backup.rs` + `verify.sh ui`（设置页真实导出 / 导入 + 截图 / log / perf） |
| FFI 接口变动 | E0 + E1 + E2 | `guardrails.sh` 的 G001（导出 ↔ 声明 ↔ Swift 引用 1:1）+ 目标测试 + `build.sh` + 隔离实例启动日志；`bash scripts/verify.sh ffi --claim "..." --record log=<log>` |
| 预览 / 图片 / 内存路径 | E3 | `bash scripts/verify.sh preview --claim "..." --with-suites --record screenshot=<png\|mov> --record perf=<analyze 输出> --record vmmap=<txt>`：guardrails + clippy + test + build + `check_preview_session.sh` + `ui_suite`（真实 Space 开预览 / Esc 关闭）+ 截图 + `perf/analyze.py` **VALID** + `vmmap` 检查点（前后对比写进证据块） |
| 粘贴 / 队列 / 拖拽 / 快捷槽位 | E3 | `bash scripts/verify.sh ui --claim "..." --with-suites --record screenshot=<png\|mov> --record log=<log> --record perf=<analyze 输出>`：`ui_suite` 只覆盖相邻基础项；粘贴 / 队列 / 拖拽 / 快捷槽位需 TextEdit / Finder 真实哨兵证据写入 log + 截图 |
| 弹窗 / 窗口 / 设置 / 引导 | E3 | `bash scripts/verify.sh ui --claim "..." --with-suites --record screenshot=<png\|mov> --record log=<log> --record perf=<analyze 输出>`（`ui_suite` + 截图 + log + perf VALID） |
| 更新 UI / 安装 | E3 | `bash scripts/verify.sh update --claim "..." --record screenshot=<png> --record install-log=<log>`：`check_update_notes.sh`（拦截 `releases.atom`）+ 真实截图 + 安装日志；更新 UI 的 perf 目前不在 `update` scope 强制（见 §11） |
| 发布 / 推送 | 全部 | `bash check_push.sh`（12 项，含 guardrails）+ 真实签名构建 + `docs/stress-test-plan.md` 的 P1 + P3 门槛 |

对应 `verify.sh` scope（与 `docs/feature-map.md` 由 guardrails G015 强制一致）：捕获 = `capture`；DB = `db`；FFI = `ffi`；预览 = `preview`；Rust 逻辑 / 单测 = `rust`；文档 = `docs`；粘贴 / 队列 / 拖拽 / 快捷槽位 / 弹窗 / 设置 / 引导 / 备份 = `ui`；更新 = `update`；发布不走 `verify.sh`。

## 5. 证据块与收据

收据由脚本生成，不手写；`--claim` 必填：

```bash
bash scripts/verify.sh <scope> --claim "修复拖拽后目标应用不激活" [--with-suites] [--record label=path]...
```

- `scope`：`docs | rust | db | capture | ffi | preview | ui | update`。`release` 不在这里——发布只走 `bash check_push.sh`。
- 收据写到 `proof/<时间>-<scope>/manifest.md`（`proof/` 已 gitignore），含状态、时间、提交、工作区状态（clean 或 diff / untracked 哈希）、版本、主张、已执行步骤与日志、已登记证据（复制后的文件、sha256、原路径）、待补证据。
- 自动部分：`docs` 只跑 guardrails；其余跑 guardrails + clippy + `cargo test`；`ffi` / `preview` / `ui` / `update` 额外跑 `./build.sh`（Swift 编译）；`preview` 加 `scripts/check_preview_session.sh`；`update` 加 `scripts/check_update_notes.sh`（拦截 `releases.atom`）。
- E2 / E3 的套件门禁：只要该 scope 定义了套件，就必须加 `--with-suites`，否则即使证据齐全也是 INCOMPLETE（退出码 3）。`db` 跑 `rust_suite` + `data_suite`；`capture` 跑 `data_suite`；`preview` / `ui` 跑 `ui_suite`；`ffi` 与 `update` 没有真实路径套件（见 §11）。
- 证据登记（`--record label=path`，可重复；`append` 也接受 `label=path ...`）必须是**普通非空文件**，按 label 校验内容并**复制进 `proof/<时间>-<scope>/evidence/`**、记录 sha256：
  - `screenshot`：`file --mime-type` 必须是 `image/*` 或 `video/*`（目录、文本、伪造后缀都拒绝）。
  - `perf`：必须是 `perf/analyze.py` 的完整输出，含 `## Instrument validation` 且 `Verdict: **VALID**`（`INVALID` 或缺段拒绝）。
  - `vmmap`：必须含 `vmmap -summary` 的 `Writable regions: … written=… resident=…` 行。
  - `log` / `install-log`：不得只有空白字符。
- 各 scope 必登记：`capture` 需 `log`；`ffi` 需 `log`；`preview` 需 `screenshot` + `perf` + `vmmap`；`ui` 需 `screenshot` + `log` + `perf`；`update` 需 `screenshot` + `install-log`。`bash scripts/proof_capture.sh <proof 目录> <名字> [window_id]` 用 `screencapture` 落盘截图；`perf/collect.sh` 采集前先备份真实库或设 `COPYATTACH_DATA_DIR`。
- 已生成的收据可以追加证据，不必重跑 E0/E1：`bash scripts/verify.sh append <proof 目录> label=path ...`，会先重新校验已登记证据（文件存在、非空、sha256 一致；丢失或篡改直接 FAILED），再重算 COMPLETE / INCOMPLETE 与退出码。
- 退出码：0 = COMPLETE（达到该 scope 的最低证据）；1 = 检查失败；2 = 参数错误；3 = INCOMPLETE（证据未齐，**不能当已实测**）。收据只有 COMPLETE 才能作为证据块的一部分。
- 失败也会保留日志；先修，不删收据。

最终回复或提交信息里贴证据块（模板）：

```
证据（已实测）
- 主张：...
- 收据：proof/20261219-201031-ui/manifest.md
- 改动前：<命令> → <失败现象>
- 改动后：<命令> → <成功现象：日志标记 / 行数 / 截图路径>
```

没有证据块 → 只能写「已实现，未实测」。失败也留证：命令、日志片段、崩溃报告路径、SQL 对账结果。

## 6. 功能地图

`docs/feature-map.md`：功能 → 用户路径 → 代码入口 → 现有证据 → 必产出的证据。改功能前先查对应行；新功能加一行。功能地图是变更入口，不是架构图。

## 7. 纠正 → 检查闭环

每次用户纠正或事故复盘，同一次改动内完成：

1. **落成检查**：`scripts/guardrails.sh` 加一条（能 grep / 脚本判定的），或加回归测试（`src/tests/`、stress 套件），或改结构 / API 让错误写不出来（优先）。
2. **删除旧的错误写法或变通**，不留示例。
3. 无法机检的才写进 `CLAUDE.md`，并注明为什么不能机检。
4. 在提交信息或证据块里写一句「纠正 → 检查」的落点；只改对话不算落地。

历史纠正与落点（诚实标注；「文字」就是还没机检）：

| 日期 | 纠正 / 事故 | 落点 |
|---|---|---|
| 2026-11-12 | 对真实库连删 765 次，「撤销」只保 1 条，三个月历史不可恢复 | 文字：写库实测前备份并核对行数（`CLAUDE.md`）；G014 只禁止脚本 `cp`，未强制备份步骤 |
| 2026-11-16 | 代码审查结论直接采信，11 条里只有 4 条能在真实 App 复现 | 文字：先真实路径复现再修（流程判断，无法机检）；证据块与替身限制由本文件约束 |
| — | 只验证替身 provider 就宣布拖拽修好 | 文字：替身不算验证（判断类）；`verify.sh` 的 E3 登记与内容校验是部分兜底 |
| — | 两个测试模块各持一份 `Once` 争抢 `Backend` 单例，6 次跑 3 次失败 | 文字 + 局部机检：`race_suite.sh` 默认 20 轮，`src/tests/mod.rs` 共享守卫 |
| 2026-12-19 | 建立本体系 | `scripts/guardrails.sh`、`scripts/verify.sh`、`docs/feature-map.md`、本文件 |
| 2026-12-19 | 对照视频审计：`verify.sh` 证据校验形同虚设、`update` 测试过时、陈旧示例未删 | `verify.sh` 普通文件 + 内容校验 + 复制进收据 + sha256 + 套件门禁；`update_notes_test.swift` 改拦截 `releases.atom`；guardrail G015；清理陈旧示例（见提交） |

## 8. 验证的 token 纪律

- 先跑检查、再读结果。验证 = 运行命令 + 读证据，不是反复推理。
- 按矩阵达到最低证据等级即停；只有被证伪或证据不足才升级。不为了安心把全部套件跑一遍。
- 推理只用在：解释失败、设计对照实验、判断证据是否覆盖真实路径。
- 临场设计的实验，验证完固化成脚本或测试；一次性丢弃的验证下次还要再花 token。

## 9. 自动化顺序

1. 加检查 / 规则（guardrail 或测试）
2. 删除旧例子
3. 给 agent 一条能跑的验证命令（`scripts/verify.sh <scope> --claim "..."`）
4. 再自动化（pre-push、CI、批量派发）

不自动化坏循环：检查可靠之前不要批量跑或自动合并；自动化会放大流程里的错误。

## 10. 现有门禁入口

| 命令 | 作用 |
|---|---|
| `bash scripts/guardrails.sh` | 静态不变量检查（秒级，见脚本内 G001–G016；CI lint job 与 `check_push.sh` 都会跑） |
| `bash scripts/guardrails.sh --selftest` | 在临时副本里逐条注入违规，证明每条检查真的能抓到（CI lint job 也会跑） |
| `bash scripts/verify.sh <scope> --claim "..." [--with-suites] [--record label=path]...` | 按变更类型跑 E0 / E1 / 套件并生成带状态（COMPLETE / INCOMPLETE）的 `proof/` 收据；证据复制进收据并记录 sha256 |
| `bash scripts/verify.sh append <proof 目录> label=path ...` | 给已有收据追加证据（先复验旧证据哈希）并重算状态，不重跑 E0/E1 |
| `bash scripts/proof_capture.sh <proof 目录> <名字> [window_id]` | 用 `screencapture` 落盘 E3 截图 |
| `bash check_push.sh` | 推送 / 发版前 12 项门禁（版本、CHANGELOG、guardrails、clippy、test） |
| `bash scripts/stress/rust_suite.sh` 等 | 真实路径套件，门槛见 `docs/stress-test-plan.md` |
| `python3 perf/analyze.py ...` | 流畅度仪表，9 条门禁任一失败即 INVALID |
| `scripts/check_preview_session.sh` / `scripts/check_update_notes.sh` | Swift 侧专项检查 |
| `python3 scripts/stress/invariants.py --db <db>` | SQL 不变量对账（收藏 / 槽位 / 撤销侧表 / 去重 / 水位） |

`check_push.sh` 的第 10–12 项（guardrails / clippy / cargo test）与 CI lint job 的 Clippy/单测步骤都直接调用 `bash scripts/verify.sh rust --claim ...`，每次执行都会生成一份真实收据（`proof/<时间>-rust/manifest.md`）。

## 11. 尚未做到的

- `guardrails.sh` 只覆盖能静态判定的不变量；粘贴权限顺序、自写抑制、落点 pid 等仍靠 E2 / E3 的真实路径证据。
- 现有套件比 `docs/stress-test-plan.md` 写的窄：真实路径只自动化了文本捕获、软删除 / 撤销（单预算）、弹窗开合、基础 UI 项、三种 DB / 磁盘故障；粘贴 / 拖拽 / 队列 / 快捷槽位 / 更新安装 / 视觉验收仍是手工证据。
- `ui_suite.sh` 自身不产出截图或录屏；E3 的视觉证据目前靠人工调用 `scripts/proof_capture.sh`（或 `screencapture`）落盘，尚未自动化进套件。
- 压测套件未接入 CI；CI 目前只跑 guardrails + selftest + clippy + test + 构建 / 发布（`verify.sh` 的收据是本地证据，不进 CI）。
- `verify.sh` 的 `--record` 校验是启发式的（普通非空文件 + 按 label 的浅层内容检查：mime / `Verdict: **VALID**` / `Writable regions` / 非空白），不能证明证据来自本次改动、本机或同一时间；manifest 没有自动校验「改动前失败 / 改动后成功」字段（靠证据块文字）；`proof/` 在本地且 gitignored，换机不保留。
- 尚无属性测试 / 状态机模型检查；弹窗生命周期与粘贴队列的状态迁移目前靠真实路径套件和代码不变量约束。
- `update` scope 没有真实路径套件：`check_update_notes.sh` 只是 URLProtocol 拦截的 E1，剩余证据靠人工截图 + 安装日志，且不强制 perf；`ffi` scope 同样没有运行时套件（`build.sh` + 人工 log）。
- `scripts/check_update_notes.sh` 已于 2026-12-19 改为拦截 `releases.atom`（覆盖匹配 / 空白 content / 缺条目 / 503 / 非法 XML / 超时 / 下载中保持 notes 七种情况），但仍算替身测试。
