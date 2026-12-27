# CopyAttach

macOS 13.3+ 剪贴板历史管理器，支持 Apple Silicon 和 Intel。Rust cdylib + SQLite → Bridging Header → Swift 6 LSUIElement。Codex 和 Claude 共用此文件。

## 开始前

1. 用一句话明确 **起点 → 用户动作 → 可观察结果**，补一条不能破坏的行为。沿用用户给的标准。修复先用同一路径复现，保存失败输出。新功能记录原行为。只有分歧影响产品选择时才问用户。
2. `bash scripts/verify.sh plan 关键词` 查入口、已有覆盖、最低重复轮数和验收目标。功能验证配置在 `docs/verification-profiles.json`，改代码前按标题查 `docs/constraints.md` 和 `docs/engineering-notes.md` 相关段落。以实际调用链为准。大缓冲必读 madvise / claim 契约。
3. 优先改 API 让误用无法发生。反复出现的纠正和事故要在本次落到回归测试或 `scripts/guardrails.sh`（含反例自测），删掉会被照抄的旧写法。仅需判断的规则才保留文字。

## 验证和验收

- 开发中只跑相关检查。交付时运行 `bash scripts/verify.sh 功能名或范围 --claim "动作与预期"`。纯文档用 `docs`，验证工具用 `tools`，纯 Rust 逻辑用 `rust`。用户路径按功能地图，跨路径取所需证据并集。新功能同步 `docs/feature-map.md`。
- 先看摘要，失败只读对应日志。退出 3 按提示 `append` 补缺口，已有收据先 `check`。相同输入与已通过步骤不重跑，除非结论被证伪或属于必要的重复实验。并发和竞态至少 8 轮，报告失败率。
- `COMPLETE` 仅表示所选范围的检查和材料齐全。逐项核对主张，`accept` 必须记录前后命令、观察和重复轮数。达到标准即停。命令、适用范围与证据要求见 `docs/verification.md`。
- 用户可见状态机的改动用 `/statechart`（`bash scripts/statechart.sh`）把 TLA+ 模型画成状态图，对照截图或录屏核对；模型与渲染结果在 `docs/statecharts/`，它不能代替真实 App 路径。

### 推导不等于验证

- 只读代码写「假设」。未走真实路径写「已实现，未实测」并点明缺口。声称「已修复 / 已确认」必须给出 **主张、前后命令与实际观察、可复查的收据路径**。原因判断还需隔离变量。替身测试只证明其覆盖层。
- 先证明观测有效且不会干扰结果。性能对照同场景基线，内存看 `vmmap -summary` 的 Writable regions。涉及热路径、内存、分发时查 `docs/constraints.md` 对应章节。

## 行为约定

- 不写代码注释。不写静默 fallback，失败显式返回、记录或中止。
- 保护真实历史与主用户窗口画面。写库实测先做 SQLite 在线备份并核对行数，失败即停。只写隔离副本，使用 `COPYATTACH_DATA_DIR`，不覆盖 HOME。**仅将需要打开 App 弹窗/预览/告警窗等会干扰主用户窗口画面的实机测试**（`ui_suite.sh`、`data_suite.sh`、`race_suite.sh`、`soak_suite.sh`、`fault_suite.sh`、`popup_cycles.sh`、`thumb_probe.sh`、`perf/collect.sh` 弹窗开合及 `proof_capture.sh` 窗口取证）交给 `npcua`（`scripts/stress/npcua_driver.py`，默认开启 PiP）在 `cua_agent` 副会话运行；`npcua` 未启动时先执行 `python3 scripts/stress/npcua_driver.py ensure` 自动通过 LaunchAgent 静默拉起，若刚重启系统/副会话未登录或锁屏则在 `/Users/wonaren/XCCCC/vs/npcua-rs` 执行 `./target/release/npcua --config config/local.json session up`（缺少 `127.0.0.2` 时先 `sudo ifconfig lo0 alias 127.0.0.2 up`）。不开窗、不干扰画面的后端/CLI/静态/备份测试（`cargo test`、`rust_suite.sh`、`prepare.sh`、`check_preview_session.sh`、`check_update_notes.sh`、`guardrails.sh` 等）直接本机运行，不依赖 `npcua`。不得把真实剪贴板内容、数据库或未脱敏截图放进提交。
- `ARCH=arm64` / `ARCH=x86_64` 各构建一次，每次紧接 `build/package_dmg.sh`。交叉编译前安装对应的 Rust target。Swift 两个目标都要通过 13.3 可用性检查，观察状态遵循 `docs/constraints.md` 的 ObservableObject 约定。
- `./build.sh` 构建正式签名 App 后重启本项目实例，先退出再 `open "CopyAttach.app"`；需要打开弹窗的实机测试实例一律在 `cua_agent` 副会话中启停，避免干扰主用户画面。仅改规则或工具无需构建 App。
- 功能或修复提交只提升 `Cargo.toml` 的 patch，开发版带 `-dev`，提交信息含版本。major / minor 需用户指示。CHANGELOG 面向用户。推送或发版才跑 `bash check_push.sh` 和 `docs/stress-test-plan.md` 的 P1 + P3，并核对正式签名。
