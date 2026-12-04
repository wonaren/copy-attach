# AGENTS.md

CopyAttach 是一个 macOS 剪贴板历史管理器：Rust cdylib 后端（`src/`）+ Swift 6 LSUIElement agent 前端（`SwiftApp/`）+ SQLite 持久化。

**`CLAUDE.md` 是本仓库权威的行为规范与架构说明，动手前先读它。** 本文件只列"立刻要用"的命令、边界与不变量，原理与实测数据见文末文档索引。

## 命令

| 目的 | 命令 |
|---|---|
| 完整构建（Rust + Swift + bundle + 签名） | `./build.sh` |
| 压力测试构建 | `STRESS=1 ./build.sh` |
| 仅 Rust release | `cargo build --release` |
| 单元测试 | `cargo test [筛选名]` |
| Lint | `cargo clippy --all-targets -- -D warnings` |
| 推送前一致性门禁（11 项，含 clippy + test） | `bash check_push.sh` |
| 打开应用 | `open "CopyAttach.app"` |
| 切换演示数据（录制演示视频用） | `./videos/demo.sh demo` / `./videos/demo.sh personal`（`status` 查看，`demo --regen` 重建） |
| 看调试日志 | `tail -f /tmp/copyattach_debug.log` |
| 看内存（只认 `Writable regions` 行） | `vmmap -summary $(pgrep -f 'CopyAttach.app/Contents/MacOS/CopyAttach') \| head -16` |

- **没有 `Package.swift`，也没有 `.xcodeproj`**：Swift 由 `build.sh` 里的裸 `swiftc` 编译，源文件用 `find SwiftApp -name '*.swift'` 收集 —— 新增 `.swift` 文件自动入编，不需要改构建脚本。
- `./build.sh` 在临时目录完成打包并验证签名后原子替换 `CopyAttach.app`。签名身份按 `Developer ID Application|Apple Development` 过滤选取，缺少可用身份时保留已有的正式签名产物。版本号从 `Cargo.toml` 注入产物 `Info.plist`（源码 `SwiftApp/Info.plist` 里是恒为 `0.0.0` 的占位值）。
- `stress_test.sh` 只解析 `$1` 的 `--generate-only` / `--measure-only`（不解析 `--quick`/`--count`），默认 10000 条，改条数用环境变量 `COUNT=1000 bash stress_test.sh`；**会把真实 `~/Library/Application Support/CopyAttach/history.db` 挪走**（退出时恢复），不要在用户数据上随手跑。全链路压测与竞态/故障/长跑套件见 `docs/stress-test-plan.md` 与 `scripts/stress/*.sh`（使用 `COPYATTACH_DATA_DIR` 隔离）。
- `./videos/demo.sh` 是同一类操作的常驻版本：演示库固定为 `demo-data/history.db`（gitignored，由 `cargo build --release --features demo-data --bin demo-gen` 生成；照片缓存在 `demo-data/images/`，首次生成需联网从 Unsplash 下载），个人库整体停放到 `<support>/personal/` 再换回，全程 `mv`/`cp` 不重写数据。它支持 `COPYATTACH_SUPPORT_DIR` 指向别处，只用于隔离测试，不影响 App 真实路径。
- `[profile.release]` 开了 `lto` + `codegen-units=1`，release 构建慢是正常的。

## 硬性约定

**每次重新构建 APP 后，关闭旧 APP 并启动新构建的 APP**：`pkill -f 'CopyAttach.app/Contents/MacOS/CopyAttach'; open "CopyAttach.app"`。

1. **不写兜底。** 主流程失败就显式暴露（返回错误/`0`/`null`、日志 + 空结果），由调用方决定。需要"以防万一"的分支通常说明主流程有 bug。
2. **推导 ≠ 验证。** 报"已修好"必须能回答：改动前在**真实调用路径**上失败、改动后成功，两次都观察到。在隔离环境验证替身不算；并发/竞态类问题要连跑 ≥8 次看失败率，不能以"这一次是绿的"收尾。
3. **观测手段先自证。** 采样点本身可能错（例：现代 macOS 拖拽剪贴板是 `Apple CFPasteboard drag`，读 `NSDragPboard` 恒为空）。先证明它能观测到已知为真的现象，再采信它给出的"没有"。
4. **版本号只允许改末尾 patch 位**（`0.105.11` 里只动 `11`），`105`/`0` 由人决定，需要联动大版本时停下问。开发期带 `-dev` 后缀，发布时去掉；CHANGELOG 纯面向用户、简洁。
5. **改任何大缓冲路径前**先读 `docs/engineering-notes.md` 的 madvise / claim 契约：`mark_pages_reusable` / `claim_pages` 必须成对且页对齐。
6. **隔离测试用 `COPYATTACH_DATA_DIR`，不要起并行 GUI。** `src/db/schema.rs` 优先读取 `COPYATTACH_DATA_DIR=/tmp/...`（未设置才回退真实库；仅 `src/stress/inject.rs` 默认路径读 `HOME`）。不要用覆盖的 `HOME` 启动 GUI；单实例守卫也会让第二个 GUI 实例直接 `exit(0)`。
7. **不在代码中写任何注释**（与 `CLAUDE.md` 一致）。用户可见字符串是中文，标识符是英文。
8. **单人维护流程**：项目仅一人维护；除非用户明确要求，不开 PR，直接在本地 `master` 工作区修改、验证并提交。

## 边界与不变量

- **FFI 三处同步**：`src/ffi/`（8 个子模块，68 个函数，另有 5 个在 `src/backend.rs`、4 个在 `src/perf.rs`）用 `#[no_mangle]` 定义、`SwiftApp/CopyAttach-Bridging-Header.h` 声明（现有 77 个 `extern "C"`）、`ClipboardBackend.swift` 封装。加接口漏掉任一处就是断链。
- **FFI 边界不许 panic**：`extern "C"` 里 panic 会 abort 整个进程。用 `try_backend()` 返回哨兵值（`0` / `-1` / `null`）。
- **内存所有权**（契约如下）：C 字符串 → `clipboard_free_string`；字节缓冲 → `clipboard_free_bytes`；u64 数组 → `clipboard_free_u64_array`；快照 `acquire`/`release` 成对，且快照内的 `char*` 仍要各自 free；预览缓冲由 Rust 拥有，靠 `PreviewBufferBox.deinit` 释放。**长度为 0 时也必须走 FFI free**（`Data(bytesNoCopy:)` 在 count 为 0 时不保证触发 deallocator）。
- **身份不变量**：条目的稳定身份是 `entry_id`（原子递增、水位持久化，Swift 收藏引用它）；`db_id` 必须按**内容 hash** 赋值，绝不按头部位置。
- **自写抑制**：`select_and_paste` 设 `pending_self_write` 标记，监控线程按**精确匹配的 changeCount** 跳过自身写入。
- `src/ffi/stress.rs` 始终编译，只有内部函数被 feature gate —— release 包里也存在 `clipboard_stress_available`。
- v0.108.0 起完全免费与开源（旧商业许可证体系封存在 `archive/commercial-v0.107` 分支）。
- **发布仓库 = 源码仓库**：Release 直接发布在 `wonaren/copy-attach`（`GITHUB_TOKEN` + `contents: write`），不再有 `copyattach-release` 镜像仓库、跨仓库 PAT 或 README 同步 workflow；应用内更新与 README 下载链接必须指向 `copy-attach`。

## 文档索引

| 文档 | 内容 |
|---|---|
| [CLAUDE.md](CLAUDE.md) | 权威：行为约定、架构、模块表、各子系统踩坑记录 |
| [docs/engineering-notes.md](docs/engineering-notes.md) | 从 CLAUDE.md 精简时移出的原理与实测数据：DB / 两阶段图片捕获与内存治理 / 预览解码 / 粘贴 / 原生拖拽 / 弹窗 UI / 启动与重试 / 签名分发 |
| [docs/design-batch-drag.md](docs/design-batch-drag.md) | 批量拖拽设计规范（v0.108.4 实装，§12/§13 覆盖 §4.3/§6） |
| [docs/stress-test-plan.md](docs/stress-test-plan.md) | 压测、竞态、故障注入与 8 小时稳定性验收方案（配套 `scripts/stress/`） |
| [docs/perf-instrumentation.md](docs/perf-instrumentation.md) | 流畅度仪表的埋点契约、门禁与基线；[perf/BASELINE.md](perf/BASELINE.md) 是已实测基线 |
| [docs/licensing-protocol.md](docs/licensing-protocol.md) | （<= v0.107.10 已归档）商业版设备身份、Lease、签名信封、HTTP 端点历史说明 |
| [README.md](README.md) | 面向用户的功能、快捷键与设计原则 |
