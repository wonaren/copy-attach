# CopyAttach perf baseline (measured)

**v0.115.1-dev 复测**（2026-12-03，Apple M5 / macOS 27.2.1 / 10 核 / 16 GB，种子 42）。
全部分析经 `perf/analyze.py` 9 条门禁 PASS（verdict VALID，self-check
`swift15_rust7_seen11_clk1_skew35us`）。原始会话报告存档于
`perf/sessions/v0.115.1/`（interactions-10k / interactions-3k / capture-chain-10k）。

测量方法：`STRESS=1 ./build.sh` 埋点构建；`stress_gen` 生成 3,000 / 10,000 条库
（与 v0.108 同一生成器同一种子，10k 库 553.5MB / 6,000 文本 + 4,000 图片）；
`COPYATTACH_DATA_DIR` 隔离实例（不碰真实库），cua-driver 经 CGEvent 注入真实按键
（方向键 / Space / Esc / ⌃⌫ / ⌘Z / ⏎ / 字母击键），pbcopy 驱动剪贴板捕获；
内存测量另开无埋点实例（埋点本身抬高占用）。

## Headline numbers（10,000 条 / 553 MB 库）

| 链路 | v0.108.1 | v0.115.1-dev | 变化 |
|---|---|---|---|
| 捕获 → UI 感知 (`capture->ui_observed`) | p50 0.30 ms | **p50 0.18 ms / p95 0.27 ms** | 持平偏好 |
| 捕获 → 列表就绪 (`capture->list_published`) | p50 103.7 ms | **p50 1.2 ms / p95 1.7 ms** | **~86× 快** |
| 列表重载 (`popup.reload`，增量) | p50 103.3 ms | **p50 1.0 ms** | 同上 |
| Swift 快照解码 (`snapshot.decode`) | p50 102.1 ms | **p50 0.53 ms** | formatDisplayPreview 惰性化 |
| `format_preview`（增量重载内） | ~99.9 ms | **38 µs** | v0.108 最大待优化点已消除 |
| 方向键 → 选中态上屏 | p50 12.7 ms | **p50 6.6 ms / p95 8.9 ms** | ~2× 快 |
| 唤出 → 内容挂载 (`open->content_appear`) | p50 43–55 ms | **p50 34 ms / p95 77 ms** | 缩短 |
| 关闭弹窗 (`popup.close`) | p50 5.6 ms | **p50 6.2 ms / p95 10.1 ms** | 持平 |
| 预览建立 (`preview.open`) | p50 9.8 ms | **p50 4.9 ms / p95 11.1 ms** | ~2× 快（IOSurface 直解） |
| 菜单 → ⌘V (`paste.menu_to_keystroke`) | p50 14.7 ms | **p50 3.5 ms**（n=3） | 快；样本少 |
| 撤销 (`undo.perform`) | p50 6.8 ms | **p50 2.0 ms / p95 14.1 ms** | 快；尾部偶发慢 |
| 缩略图解码 (`thumb.decode_total`) | p50 3.6 ms | **p50 16.2 ms / p95 28.1 ms** | ⚠️ **回退** |
| SQLite 写穿 (`db.write`) | p50 1.11 ms | **p50 0.98 ms** | 持平 |
| 冷启动 → verdict 落盘 | 203–229 ms | **232–238 ms**（3k 库同） | 持平 |
| 空闲 CPU | 0.0% | **0.0%**（15×1s 全 0） | 持平 |

## 回退与待办

1. **`thumb.decode_total` 3.6 ms → 16.2 ms（回退）**：拆解 `ffi_read` 0.09 ms +
   `imageio` 0.7 ms + `queue_wait` ~0 ms，合计不到 1 ms，**15 ms 缺口不在已埋点的
   子阶段内**——时间在解码管线的未覆盖部分（疑似主线程调度/解码队列建模口径变化）。
   需要补埋点定位，不能断言是真实劣化还是口径变化。
2. **`search.query` 55 ms（fts）/ 49 ms（like）**：v0.108 记载 FTS 命中 10.2 ms。
   本轮 `lorem` 命中 973 行（10k 库）。FTS 与 LIKE 路径耗时几乎相同，
   疑似三路 SQL 中元数据 LIKE 全扫主导，待优化。
3. **`paste.menu_to_keystroke` / `undo.perform` 样本少且尾部抖动**（undo 在 3k 库
   p50 38 ms vs 10k 库 2.0 ms 倒挂），需要更大样本量的专项测量。

## 内存（vmmap Writable regions，无埋点实例）

| 场景 | footprint | resident | written |
|---|---|---|---|
| 10k 库冷启动空闲（无弹窗） | **28.2 MB** | 23.3 MB | 23.1 MB |
| 3k 库冷启动空闲（无弹窗） | **25.5 MB** | 21.0 MB | 20.8 MB |
| 10k 弹窗稳态 | **58.3–59.3 MB** | 61–66 MB | 54–60 MB |
| 10k 十二轮开合后 | **59.1–59.8 MB** | 67–72 MB | 59–65 MB |
| 10k 浏览 3 张大图预览后关闭 | **62.4 MB** | 53.0 MB | 45.6 MB |

footprint 开合零累积（59 vs 60 MB）；`written` 高出 footprint 的部分在可回收分区。
预览内存较 v0.108 同场景（72.4 MB 且不回落）改善明显——IOSurface 直解生效。

## 数据生成吞吐（种子 42，同 v0.108 口径）

| 规模 | 耗时 | 速率 | 库体积 |
|---|---|---|---|
| 3,000 条（1,800 文本 / 1,200 图） | 11.7 s | 256 条/s | 166.3 MB |
| 10,000 条（6,000 文本 / 4,000 图） | 40.0 s | 250 条/s | 553.5 MB |

## 口径说明（重要）

- 「快照解码 / 列表重载 / 捕获→列表就绪」的 10k 数字取自**增量捕获链路**（新条目
  入列触发的重载），3k 库首轮数字含首屏全量解码，两者不可横向比较。
  增量重载在惰性格式化后已不随行数增长。
- 冷启动数字口径为「进程 spawn → self-check verdict 落盘」，不含 `open` 自身的
  LaunchServices 开销（v0.108 的 60–77 ms「进程出现」段本轮未单独测量）。
- 按键注入经 cua-driver（CGEventPostToPid），与真实键盘在事件分发上一致，
  但 `popup.show`/⌥Space 链路严格说走了 reopen 路径（`open` 触发
  applicationShouldHandleReopen → togglePopup），`open->content_appear` 链不受影响。

---

## 历史基线（v0.108.1，151 条小库仪器自检轮）

The UI used to discover a capture by polling the backend every 500 ms. It now
blocks on a Rust condvar that the capture path signals, so "captured" -> "known
to the UI" is bounded by scheduling, not by a timer period.

| chain | before | after |
|---|---|---|
| capture -> UI noticed (`capture->ui_observed`) | p50 134,688 us / p95 521,611 us | **p50 323 us / p95 463 us** |
| capture -> list published (incl. rebuild) | (bounded by the same 500 ms poll) | p50 13,791 us / p95 15,069 us |
