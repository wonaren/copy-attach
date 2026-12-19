# CLAUDE.md

CopyAttach 是一个 macOS 剪贴板历史管理器：Rust 后端（cdylib）+ Swift 前端（LSUIElement agent app）+ SQLite 持久化。

本文件只放规则、不变量和「不要做」。实测数据、机制细节与事故记录在 `docs/engineering-notes.md`（末尾「从 CLAUDE.md 移入的细节」一节保存了本文件精简前的原文）。

## 验证与验收（先读）

完整体系见 `docs/verification.md`；功能 → 用户路径 → 证据对照见 `docs/feature-map.md`。

- **验证是主流程，不是收尾**：能机检的规则进 `scripts/guardrails.sh` 或回归测试，机检不了的才留在文字里。废弃写法直接删除，不留示例。
- **主张分级**：只能写「假设」「已实现」「已实测」。「已修复 / 已确认 / 原因就是 X」只属于已实测，且必须附证据块：改动前失败 + 改动后成功 + 命令 + 产物（`proof/<时间>-<scope>/manifest.md`）。没有证据块就写「已实现，未实测」。
- **按变更类型取证**：用 `bash scripts/verify.sh <scope> --claim "…"` 生成收据；按 `docs/verification.md` 的矩阵取最低证据等级（E0 静态 → E1 测试 → E2 真实路径 → E3 GUI / 性能 / 内存）。收据必须 COMPLETE（退出码 3 = 证据未齐，不能算已实测），并附改动前后的观察。达到即停，只有被证伪才升级。
- **纠正 → 检查**：每次用户纠正或事故复盘，同一次改动内必须落成 `scripts/guardrails.sh` 的一条检查、一个回归测试，或一次让错误写不出来的结构 / API 改造，并删除旧写法。只加文字规则不算修完。
- **不重复深挖**：先跑检查与已有套件，不用推理代替命令输出，不临场重造已有验证路径；新实验固化成脚本或测试。

## 行为约定

- **构建后必须重启 APP**：`pkill -f 'CopyAttach.app/Contents/MacOS/CopyAttach'; open "CopyAttach.app"`
- **从第一性原理分析代码**：先理解核心数据流和不变量，再逐层验证实现。不依赖注释、命名或架构图，它们可能过时。
- **不要搞兜底实现**：不写 fallback。主流程失败要显式暴露（panic、返回错误、日志 + 空结果），由调用方决定。
- **不写注释**：代码里不写任何注释。

### 推导不等于验证（硬约束）

**「已修复 / 已确认 / 原因就是 X」必须在真实路径上有实测证据，否则只能表述为假设。** 报「已修复」前要能回答：改动前失败、改动后成功，两次都在真实场景里观察到。做不到就明说「尚未实测」。

- **替身不算验证**：单独构造的 `NSItemProvider`、手写剪贴板样本、脱离调用链跑的函数都不是被测对象。曾单独验证 provider 能注册 5 种 UTI 就宣布拖拽修好，SwiftUI `.onDrag` 真实路径根本没测。
- **先证明观测手段有效**，再采信它给出的「没有」。拖拽剪贴板是 `Apple CFPasteboard drag`，读 `NSDragPboard` 恒为空。
- **并发/竞态问题至少连跑 8 次**并看失败率，单次全绿不能收尾（曾有两个测试模块各持一份 `Once` 争抢 `Backend` 单例，6 次跑 3 次失败）。
- **观测动作不能改变被测对象**：数据库隔离只用 `COPYATTACH_DATA_DIR`，不覆盖 `HOME`；判定结束看日志标记，不要用有副作用的探询（反复新建 SQLite 连接轮询会把自己注入被测内存）；第二个 GUI 实例会被单实例守卫 `exit(0)`。
- **任何会写库的实测前先备份真实库，并核对行数一致**。删除、清空、批量导入、迁移尤其如此。曾对真实库连删 765 次，撤销上限只保留 1 条，三个月历史不可恢复：
  ```bash
  DB="$HOME/Library/Application Support/CopyAttach/history.db"
  BK="$HOME/Library/Application Support/CopyAttach/backups/history_backup_$(date +%Y%m%d_%H%M%S).db"
  sqlite3 "$DB" ".backup '$BK'"
  sqlite3 "$BK" "select count(*) from clipboard_history;"   # 必须与当前库一致
  ```

## 构建与测试

```bash
./build.sh                             # 构建全部（Rust + Swift）并签名
STRESS=1 ./build.sh                    # 编译 stress-test 特性
cargo build --release                  # 仅 Rust
cargo test                             # 默认特性 204 个用例（3 个 #[ignore]）
cargo test test_add_text_item          # 按名称匹配
bash scripts/guardrails.sh             # 静态不变量检查（秒级，每次改动）
bash scripts/verify.sh <scope> --claim "…"  # 按变更类型跑 E0–E3 / 套件并写 proof/ 收据，见 docs/verification.md
bash stress_test.sh                    # 压测编排，COUNT=1000 快速；仅解析 --measure-only / --generate-only
bash scripts/stress/rust_suite.sh      # 真实路径删除/撤销 + 不变量对账
bash scripts/stress/data_suite.sh      # 数据集 / 捕获 / 弹窗开合
bash scripts/stress/ui_suite.sh        # GUI 交互（cua-driver）
bash check_push.sh                     # 推送/发版前 12 项门禁（含 guardrails + clippy + test）
tail -f /tmp/copyattach_debug.log      # Swift + Rust 统一日志
```

**版本号与 CHANGELOG**：
- 唯一生效版本源是 `Cargo.toml` 的 `version`，`build.sh` 注入产物 Info.plist（`SwiftApp/Info.plist` 的 `0.0.0` 是死值占位）。开发版带 `-dev` 后缀，发布版去掉。每次功能/修复提交都提升版本号并写入提交信息。
- **只允许改末尾 patch 数字**，绝不改 minor 与 major；需要联动时停下等用户指示。
- CHANGELOG 纯面向用户，简洁凝练。

### 内存测量

- 只认 `vmmap -summary $(pgrep -f 'CopyAttach.app/Contents/MacOS/CopyAttach') | head -16` 的 `Writable regions` 行：`written` = phys_footprint 来源（含已压缩换出的脏页），`resident` = 真正占用 RAM，`swapped_out` = 已压缩换出。不用 footprint / 活动监视器单值；测量时不开 MallocStackLogging、不用 AX 驱动。
- footprint 远大于 resident 是记账问题，不是回收问题。~36–44MB 是稳定底线，不是泄漏。
- 不要加 `malloc_zone_pressure_relief`：实测收不回任何东西。
- 刚升级后后台内存偏高，先确认日志里已出现 `metadata migration complete`（缩略图迁移是一次性事件，`METADATA_VERSION = 4`）。

### 性能测量（流畅度仪表）

改热路径前后用仪表实测，不要推测。详见 `docs/perf-instrumentation.md` 与 `perf/BASELINE.md`。
- 开启：`defaults write cc.wonaren.copyattach PerfTracing -bool true` 后 `open "CopyAttach.app"`（`open` 不继承 shell 环境变量）。
- 采集：`bash perf/collect.sh launch` / `smoke N` / `analyze <start_ms>`，或 `python3 perf/analyze.py /tmp/copyattach_debug.log --session-start <ms>`。
- 分析器 9 条门禁任一失败即判 INVALID（返回码 2），这时数字不可信。

### 分发与签名

- v0.108.0 起免费开源，无 License Server；商业版封存在 `archive/commercial-v0.107` 分支与 `v0.107.10-commercial-final` 标签，不要重新引入授权代码。
- Homebrew cask 在 `wonaren/homebrew-tap`，由 Release job dispatch 自动同步，无需手改。
- CI（`.github/workflows/build.yml`）：`build` job 必须声明 `environment: src2release-env` 才读得到签名 secrets；证书配了却找不到身份必须 `exit 1`；公证作用于 `build/package_dmg.sh` 产出的最终 DMG。
- Release 直接发到 `wonaren/copy-attach`；应用内更新与 README 链接都指向它，资产路径 `releases/download/v<version>/CopyAttach-<version>-macos-<arch>.dmg`。
- 必须用正式签名身份构建（ad-hoc 的 cdhash 每次都变，影响 TCC/辅助功能授权）。`build.sh` 按 `Developer ID Application|Apple Development` 过滤取身份，不要改成「取第一个 codesigning 身份」。验证：`codesign -dv --verbose=4 CopyAttach.app | grep Authority` 必须是身份证书而非 `Signature=adhoc`。

### 测试隔离

- 数据目录覆盖只用 `COPYATTACH_DATA_DIR`（`get_persist_dir` 优先读它）。其他环境变量：`COPYATTACH_PERF`、`COPYATTACH_SUPPORT_DIR`（`videos/demo.sh`）。
- 初始化 FFI 是 `clipboard_init_with_threshold_and_favorites`，不存在 `clipboard_init`。
- 单实例守卫：第二个 GUI 实例直接 `exit(0)`（日志 `Another CopyAttach instance … is running`）。测隔离实例前先退出已有进程，或只跑 Rust 测试。

## 代码库架构

### Rust 后端（`src/`，cdylib → `libcopy_attach.dylib`）

| 模块 | 职责 |
|---|---|
| `ffi/` | FFI 导出（8 个子模块）：`snapshot` / `search` / `init` / `accessors` / `paste` / `history` / `backup` / `stress` |
| `db/` | SQLite write-through：`schema`（连接/FTS5/`user_version` 迁移/`COPYATTACH_DATA_DIR`）、`crud`、`search`（FTS/LIKE）、`backup`。禁用 mmap，4MB page cache |
| `monitor.rs` | 每 500ms 轮询 changeCount，write-through DB，ignore rules；同一次复制的连发写入折叠为一次捕获（`BURST_QUIET` / `BURST_REPEAT_WINDOW`） |
| `backend.rs` | `OnceLock<Backend>` 单例、entry_id、原子计数器、自写抑制、变更等待、捕获计数（只在 monitor 真实捕获时 +1，驱动复制音效）、`clipboard_nudge_monitor` 快速轮询窗口 |
| `image.rs` | 解码多格式，**编码只有 PNG**，缩略图等比 fit 进 920×200px，FNV-1a 哈希 |
| `macos.rs` | NSPasteboard、CGEventPost、AX 权限。cfg-gated，非 macOS 为空桩 |
| `ignore.rs` / `history.rs` / `types.rs` / `perf.rs` | 忽略规则 / 去重头插纯函数 / 领域模型 / 流畅度仪表 |
| `tests/` / `bench_tests/` | 单元测试；`bench_tests` 需 `stress-test` 特性 |
| `stress/` / `demo/` | feature-gated 的压测数据与演示库（`src/bin/`、`videos/demo.sh`） |

### Swift 前端（`SwiftApp/`）

LSUIElement agent app：无 Dock 图标，只有 MenuBarExtra + 浮动 NSPanel。后果：
- 它不是合法粘贴目标，`CGEventPostToPid` 的目标 pid 绝不能是自身。
- nonactivating panel 上浮期间收不到 `applicationDidBecomeActive`；预览捏合手势需要 `NSApp.activate` 真实激活。
- 主弹窗与设置窗用 `.titled + .fullSizeContentView` 拿系统圆角，其余面板是无边框 NSPanel。

目录：`App/`（AppDelegate、窗口管理）、`Popup/`（主弹窗）、`Preview/`（预览与钉图）、`Queue/`（粘贴队列与批量派发）、`Settings/`、`Hotkey/`、`Onboarding/`、`Backend/`（模型与缓存）、`Update/`、`Utility/`、`Stress/`（需 `STRESS=1`）。根目录有 `CopyAttachApp` / `ClipboardBackend`（FFI 封装）/ `HotkeyManager` / `ColorTheme`。

### FFI

`SwiftApp/CopyAttach-Bridging-Header.h` 与 Rust 导出 1:1（`src/ffi/` + `backend.rs` + `perf.rs`）。新接口同步改 Rust 模块、Bridging Header 与 `ClipboardBackend.swift`。

## 不变量与禁忌（改动前先读 `docs/engineering-notes.md` 对应章节）

### 数据与捕获

- **db_id 不变量**：内存条目的 `db_id` 必须指向该条目在 DB 中的行，只用它自己的写库结果赋值，绝不按头部位置；写行再回填行号要持 DB 锁跨过内存写；删除按 (entry_id, db_id) 双重匹配。
- **稳定 ID**：按 `entry_id`（AtomicU64 单调递增，持久化高水位）寻址，不用数组索引。
- **自写抑制**：自身写剪贴板必须设 `pending_self_write`，monitor 按 changeCount 跳过。
- **两阶段图片捕获**：Phase 1 同步 hash + 缩略图并排队；Phase 2 编码完整 PNG，SQLite 提交后才发布到列表。Phase 2 是单 worker + 单槽有界队列，不要改回无界。
- **内存治理**：启动不读剪贴板；图片表示按 PNG→TIFF→JPEG→GIF→WebP→BMP 取第一个存在的，不比较体积；预览解码走 Rust，不走 ImageIO，不用 `imageops::resize`。**改任何大缓冲路径前必读 madvise / claim 契约章节。**
- **收藏**：`clipboard_favorites(entry_id)` 表是唯一权威。自动清理按全部活行算阈值，收藏与快捷槽位条目受保护。Swift 的 `favoriteIds` 只是快照镜像，不要写回 UserDefaults，也不要在列表发布时剪枝。
- **软删除**：删除只往 `clipboard_deleted` 侧表插一行，载荷行一个字节不动。不要改成 `clipboard_history` 上的 `deleted_at` 列（整行重写会读写 blob，实测 +24MB 滞留）。
  - 所有活行查询都要加 `id NOT IN (SELECT row_id FROM clipboard_deleted)`。
  - 撤销栈由 DB 派生；上限存在 `clipboard_meta.undo_budget_bytes`（`>0` 字节、`<0` 条数、`0` 不限，默认 `-1`）。淘汰预测必须在删除**之前**算。
  - 撤销 = 读回载荷 → 插入 + dedup → 删旧行 → 恢复收藏与槽位。
  - `clipboard_clear_history` 与备份覆盖恢复都硬删，**必须连侧表一起清**，否则恢复的条目会变成「已删除」。
- **搜索**：统一在 Rust/SQLite 完成。<3 字符走 LIKE 全表扫是语义承诺（必须命中长文中段），不要删。图片 `label` 列恒为空，不支持按尺寸搜索，不要对外宣称。

### 图片与预览

- **快照**：批量读取用 `clipboard_snapshot_acquire/release`（一次加锁，之后无锁；`SnapshotRow` 不含全文）。新功能优先用它。
- **列表缩略图 NSCache 弹窗关闭时不清空**；只在清空历史、撤销删除、恢复备份时清空。
- **预览缓存**只在一个会话内复用；弹窗与设置「快捷键」页共享引用计数会话，最后一个宿主关闭才清空。每次 await 后检查取消与会话身份，旧结果不能写回缓存。
- **预览直接解码进 IOSurface**（`clipboard_preview_dims` → `clipboard_decode_preview_into` → `layer.contents = surface`）。**不要改回 CGImage/NSImage**：CoreAnimation 会多复制两份且永不归还（46MB 对 21MB）。2048px 是缩放下限，不是上限。
- `clipboard_get_image_full_by_db_id` 只读 SQLite，仅用于 GIF 预览兜底与右键「复制图片」，不是预览主路径。
- 显示框按宽/高约束，不按长/短边（竖图会纵向溢出）。

### 粘贴、队列、拖拽

- **两阶段粘贴**（`prepare_paste_by_id` + `send_paste`）：**权限检查必须早于任何剪贴板写入**（未授权时写板会毁掉用户内容）。`delivery_mode` 1 只写板、不调 `send_paste`。prepare 与 send 之间 Swift 必须先关闭弹窗并失焦。图片只走临时 PNG + `public.file-url` 一条路径。返回码契约见 notes。
- **粘贴目标 pid** = `source_app.pid`（用户打开弹窗前的 app，由激活通知事件驱动，不轮询），绝不能是自身。
- **粘贴后必须归还前台**：调 `ClipboardBackend.restorePasteTargetFocus()`，否则预览激活过的情况下目标 app 留在后台、光标回不到输入框。
- **快捷槽位 tap**：`QuickSlotEventTap` 必须在专用 `.userInteractive` 线程跑 `.defaultTap` 并持 activity assertion（否则冻结全系统输入）；secure input 下不要抢启用，轮询 `IsSecureEventInputEnabled()` 待结束再恢复。`ImageDecode` 预览 session 挂在 `QuickSlotSettings` 上，不挂单个 popover。
- **粘贴队列**：⌘C 只维护有序数组，不写剪贴板、不触发重捕获。启动前 `pruneStaleEntries`（空快照不剔除），`QueueEventTap` 成功才允许 dismiss。合成事件按 `eventSourceUnixProcessID` 识别，不按时间窗。`clear()` / `cancel()` 必须同时拆 Tap 与 HUD。`.keystrokeNotDelivered` 前进而不重试（重试会重复粘贴）。
- **批量拖拽**：拖拽载荷是空占位，内容一条都不走 drop（接收方会选中 drop 内容，紧随的 ⌘V 会替换首条），全部由派发器 `prepare → send_paste(落点 pid)` 送出。落点用 `AXUIElementCopyElementAtPosition` 的顶层元素 owner pid，不要回到「前台应用 + 窗口几何」。落点非前台时显式 activate 并确认。派发前关闭弹窗。HUD 只说「已发送」。

### 弹窗与窗口

- **生命周期**：`LifecycleState`（closed/opening/open/closing）；closing 阶段再按快捷键走 `reverseToOpen()`，不要冷启动重建。
- **开合缩放不走 SwiftUI `scaleEffect`**（每帧重新栅格化整棵树，字形位图永久滞留），用窗口层 `setContentScale` + `CASpringAnimation`。保留淡入看门狗。
- **关闭**：前必须 `makeFirstResponder(nil)`；失焦关闭由 0.4s Timer 保证执行；关闭时置空 `contentView` 与 `popupHostingView` 释放视图图。
- **窗口层级**：弹窗与 `.mini` / `.large` 预览同为 `.floating`；预览必须在 `NSApp.activate` 之后显式 `orderFrontRegardless()`，否则被弹窗盖住。引导：弹窗 → 遮罩 +1 → 卡片 +2。
- **背景与圆角**：窗口 `backgroundColor` 用 `NSColor(white: 0, alpha: 0.001)`，**不能用 `.clear`**（会丢系统圆角）。圆角交给窗口，不要自己画。`.titled` 窗口要 `hosting.safeAreaRegions = []`，`PopupHostingView.mouseDownCanMoveWindow = false`。
- **两个背景 token 要一起改**：`popupBackground`（不透明，给有材质垫底的主弹窗）与 `popupBackgroundSolid`（半透明，给无材质的大预览、更新完成窗、引导卡、槽位拨盘）。
- **无边框预览窗必须保持 `.borderless`**（改 `.titled` 会让弹窗 resign key 而关闭），由 `SquircleMaskView` 自裁。`PreviewShellGeometry.cornerRadius`（20，实测得出）是窗口遮罩与图片下沿的唯一来源；改它前先重测系统窗口圆角。
- **减弱动态效果**：所有动画走 `Utility/AppleMotion.swift` 的 `ReduceMotion`，不在调用点各写判断；alpha 淡入淡出也要归零。系统值只读 `CFPreferencesCopyAppValue("reduceMotion", "com.apple.universalaccess")`（`NSWorkspace` 与 `@Environment` 的值缓存到进程退出），不依赖通知。`.titled` 窗口在 `orderFront` 前设 `animationBehavior`；frame 动画关闭时直接 `setFrame` 并同步回调；`CABasicAnimation` 时长 0 会被当成 0.25s。设置页二级弹层在开关开启时走 `settingsPanel` 自建 NSPanel（内铺 `NSVisualEffectView`）。
- **侧边悬浮预览**：鼠标与键盘两条入口由 `HoverPreviewSource` 隔离。键盘轨锚点滞后一帧是常态，**不要在 `scheduleKeyboardPreview` 的「锚点不匹配」分支里加 `closeHoverPreview()`**。mini 的悬停提示用 `PreviewHostingView` 的 NSTrackingArea；展开到 `.large` 在动画 completion 里才安装并 activate。
- **Esc**：大预览要两步（先关预览再关弹窗）；只有侧边气泡时一步关弹窗；编辑备注或队列非空时先取消该状态。
- **选中高亮**用 `NSColor.selectedContentBackgroundColor`，不用 `controlAccentColor`（白字对比度低于 AA）；删除红向黑混合 22%；选中行不画来源胶囊。
- **底栏数量的 `.contentTransition(.numericText())` 必须包在 `.drawingGroup()` 里**（否则每次变化滞留约 1.4MB）。切标签 = 先滚到顶、再切 filter。
- 右键「另存为…」期间用 `isPresentingModalPanel` 屏蔽 resign-key 关闭。
- 菜单栏找回 chip 文案必须短，加长会把更新徽标挤出 500pt 窗口。
- 来源应用图标缓存**没有负缓存**（会把「已卸载」永久固化，重装后仍显示占位符）。

### 引导（`Onboarding/`）

- 浮窗 `canBecomeKey=false`（取 key 会让弹窗失焦关闭），首击靠 `acceptsFirstMouse`。
- 聚光灯遮罩必须 `ignoresMouseEvents=true` 点击穿透；洞是目标控件，不是整个弹窗。
- 欢迎卡与进度卡是同一个窗口，形变尺寸用显式常量。步骤只由 `OnboardingGuide.record(_:)` 的真实事件按严格顺序推进。

### 更新

- 检查更新：GitHub `releases/latest` HEAD 与 healthz **并行竞速**，取最快成功者，缓存 15 分钟；不要改回串行。
- 更新徽标只在真实升级时出现（`-dev` 版本一律算有更新）；进度文字用 `monospacedDigit` + `fixedSize` 防抖。
- 更新完成小窗只在剥离 `-dev` 后版本精确相等时弹出；更新日志从本地读，取不到就明示不可用。

## 构建依赖

macOS 15.0+、Xcode 16+（macOS SDK 15.0）、Rust 1.75+、Swift 6+。

## 相关文档

- `docs/verification.md`：验证与验收体系（主张分级、证据等级、变更类型 → 证据矩阵、纠正 → 检查闭环）
- `docs/feature-map.md`：功能 → 用户路径 → 代码入口 → 验收证据
- `docs/engineering-notes.md`：所有子系统的原理、实测数据与修复史
- `docs/design-batch-drag.md`：批量拖拽设计（历史；行号已漂移，以代码为准）
- `docs/design-pin.md`：钉图设计（历史；捏合缩放已重新加入，以代码为准）
- `docs/stress-test-plan.md`：压测、竞态、故障注入与长跑验收门槛
- `docs/perf-instrumentation.md`：流畅度仪表
