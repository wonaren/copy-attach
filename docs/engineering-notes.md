# 工程笔记（Engineering Notes）

本文档保存 CLAUDE.md 精简时移出的详细设计原理、实测数据与修复史。改动相关子系统前，先读对应章节。全局规则见 `CLAUDE.md`，专项不变量见 `docs/constraints.md`。

---

## 数据库（`src/db/`）

- **禁用 mmap + 4MB LRU page cache**（`cache_size=-4096`，负数按 KiB 计 = 4MB）：FTS5 trigram 索引若被 mmap 会整段计入驻留内存，实测 ~1:1 RSS 膨胀，故全部走有界页缓存。
- **FTS 索引尺寸上限（0.99.16）**：`FTS_MAX_INDEXED_TEXT_LEN`（512K 字符）以上的 text 行不建 trigram 索引——实测索引放大 ~6.4×（10.6MB 文本 → 68MB DB）、2MB 文本同步插入 ~170ms，无上限会让大文本把捕获路径卡数百 ms 且 DB 无界膨胀；不入索引的行在 ≥3 字符查询时由 `db::search_history` 走 LIKE 兜底（只扫罕见的超大行，子串语义不丢，见 `test_fts_cap_skips_huge_text` 绊线）；触发器以 DROP+CREATE 替换旧版无上限触发器（触发器按库持久化，IF NOT EXISTS 不会更新存量），启动时清理存量超大行（幂等，`test_fts_cap_legacy_oversized_rows_evicted` 覆盖）。
- **WAL + `synchronous=NORMAL`**：捕获/粘贴的 insert+dedup+trim 合并为 `persist_entry_to_db` 单事务一次 WAL append（1 次 fsync 而非 3 次），读（搜索/缩略图）不再被写阻塞。
- **text 行持久化 preview/label/text_hash**（`hash` 列复用作 text_hash，算法为稳定 FNV-1a 64——std `DefaultHasher` 文档不保证跨版本稳定，持久化后若漂移会让旧行去重失配）。`ensure_history_table` 以 `PRAGMA user_version` 门控：0=旧库 text 逐行回填、1=0.99.15-dev 的 DefaultHasher text 值全量重算、2=text 已 FNV（同步盖 2）、3=text+image 全 FNV。冷启动 `load_history_from_db` **只读元数据列、绝不读 `text` 列**；无 preview 的 text 行视为未回填损坏，显式跳过并日志（不回读 text 兜底）。
- **图片 hash 同为 FNV-1a（`types::fnv1a`）**，旧 DefaultHasher 值的迁移（user_version 2→3）在 `ffi::init::spawn_image_hash_migration` 后台线程逐行解码重算（`schema::migrate_one_image_row`：一次只锁 DB 一行、解码在锁内逐行进行，捕获只等单行解码而非整库；每行完成后同步镜像进内存条目，同会话重复复制即时去重；完成盖 3，中断幂等重跑，不可解码行显式计数不阻塞盖章；stress-test 构建跳过——其 DB 全部新生成）。
- **dedup/trim 索引化**：`idx_history_type_hash(entry_type, hash)` 使 `delete_matching_entry` 从全表扫描变索引查找（text 仍带 exact-text 谓词兜底防 2⁻⁶⁴ 碰撞误删），`trim_db_history` 现按「最旧 N 条可清理行」删除：`excess = 活行总数 - 阈值`，候选行排除收藏与快捷槽位，`DELETE ... WHERE id IN (SELECT id ... ORDER BY timestamp ASC LIMIT excess)`，稳态每次捕获只触达被删的那 1 行；10 000 行实测 insert+trim 事务中位 0.34ms（旧「最新侧 OFFSET 截止值」形态 0.41ms；中途引入收藏排除后曾因索引不覆盖 entry_id 退化到 1.9ms，已改回）。
- **启动裁剪阈值 = 用户设置，不是编译期常量（0.108.2 修复）**：阈值存在 Swift 的 UserDefaults 里，Rust 在 init 时读不到，于是曾用 `INIT_LOAD = DEFAULT_CLEANUP_THRESHOLD`（3000）裁剪，之后才由 Swift 把用户设置推入——用户设 5000/10000 时每次启动都会永久删掉超出 3000 的部分，而设置面板仍显示他的阈值。实测（release 构建）：部署 10000 行库 → 启动后 `select count(*)` 只剩 3000。**stress-test 构建用 `#[cfg]` 把上限写死成 10000，正好掩盖了这个 bug**——这正是「测试构建改行为不改代码路径」的典型陷阱，所以性能数据必须在 product 构建上复核。现改为由 Swift 先读偏好、经 `clipboard_init_with_threshold_and_favorites` 传入，init 的 load 与 trim 共用该值（clamp 到 [100,10000]，未设置则回落 3000），并在同一入口顺带迁移旧的收藏列表。绊线：`test_startup_bound_honours_user_threshold_above_default`。

- **收藏是 DB 表，不是 Swift 侧集合（0.108.5）**：收藏曾是 UserDefaults 里的 `Set<entry_id>`，而所有自动裁剪（捕获写穿、启动、改阈值）都直接按 `(timestamp,id)` 删最旧行——条目被删后，下一次列表发布 `pruneFavorites` 就把失效 id 永久剔除。表现是「收藏过一阵子就掉，更新版本后尤其明显」：更新=重启，重启必跑启动裁剪；且 0.108.2 之前启动裁剪还固定按 3000 删。现在收藏落在 `clipboard_favorites(entry_id)` 表（**不是行上的列**：重复复制会删除旧行再插入同 entry_id 的新行，列会丢，表按 id 天然跟随）：`trim_db_history` / `clipboard_trim_oldest_percent` / 启动裁剪排除收藏与快捷槽位。0.111.19 起自动清理阈值包括所有活行，`load_history_from_db` 保留所有受保护条目，并用剩余名额加载最新普通条目；打包快照每行带 favorite 标志位，Swift 不再持久化收藏、也不再有 prune。旧 UserDefaults 列表由 `clipboard_init_with_threshold_and_favorites` 在**启动裁剪之前**导入（否则第一版升级就会先删掉收藏再导入）。验证：绊线 `test_trim_db_history_never_evicts_favorites`（反向对照：还原旧 SQL 即失败）；0.108.5 的真实 app（独立 bundle id + 独立 DB）实测 105 行 / 阈值 100 / 收藏 1、2 在裁剪后仍在，打包 102 行、Swift 解码 102 行并发布。
- **元数据覆盖索引 `idx_search_meta(entry_id, label, custom_label, source_name)`**：label/custom_label/source_name 排在 text/png_data/thumb_data 之后，元数据 LIKE 全扫会沿每行 overflow 链走过载荷；测试库上 10k 行 11.8ms→0.86ms（无 auto-vacuum 42.8→0.91ms），用户库（1.6k 行、大图）2.8→0.16ms。测试 `test_search_meta_index_matches_large_blob_rows`。
- **备份导出锁范围**：`clipboard_export_backup` 只在 `VACUUM INTO` 期间持有 DB 锁（`export_backup_begin`），后续清理、二次压缩与改名在锁外进行（`export_backup_finish`）；无删除行时跳过第二次 `VACUUM`。Swift 设置页导出放后台并在进行中禁用导出/恢复按钮，不再阻塞主线程与捕获。

## 搜索

- searchText → CJK 感知 debounce（CJK 150ms / ASCII 80ms）→ 离线线程过滤 → cached searchResults。
- 全文搜索走 SQLite FTS5 trigram 索引（`db::search_history`：≥3 字符用 `MATCH` 子串匹配 + 对超出索引上限的超大文本行做 LIKE 兜底；<3 字符退回 LIKE 全表扫描，`clipboard_search_ids` 返回匹配 entry_id）。全文只存在 DB，内存历史 Vec 不持正文（Text 条目只带 preview/label/text_hash，粘贴/预览/拖拽按 `db_id` 从 DB 按需载入，与图片同约定）。
- **LIKE 回退是有意保留的语义承诺**：1-2 字符查询必须命中长文中段（曾提议改扫内存 preview 换取无磁盘读，因静默丢失长文中段匹配被否——`test_search_short_query_matches_full_text_middle` 是语义绊线）；已知代价是首两次击键的全表扫描与 LIKE 仅 ASCII 大小写折叠。
- 元数据字段匹配（label、custom_label、source_name）统一在 Rust/SQLite 侧由 LIKE 子串检索完成（图片条目 label 列恒为 NULL 不落库，不支持按尺寸检索，图片按备注与来源应用匹配），Swift 侧仅需按 matchIds 筛选并辅以动态日期分组（DayGroup 是 UI 派生文本）。FTS 索引同步用 SQLite 触发器（AFTER INSERT/DELETE on `clipboard_history`，触发器 DROP+CREATE 以替换旧版无上限触发器，backfill 只跑一次且含上限条件，启动时清理存量超大行）。
- 行渲染（`ItemRowView`）：无 `#` 的文本跳过正则、hex 色票 NSImage 按色值缓存（`swatchCache`，countLimit 64）——不再每帧 lockFocus 现画。搜索栏固定 index 0，项目从 index 1 开始。

- **超大文本兜底搜索先 `octet_length(text) > ?1`**：`length(text)` 在 WHERE 中必须读出全文才算字符数，每次 ≥3 字符搜索都会把全库正文读一遍（10k 库 41.0→2.6ms，用户库 8.1→0.17ms）。`octet_length` 取自记录头且字节数恒 ≥ 字符数，可作无损预过滤；保留 `length(text) > ?1` 以匹配索引上限口径。绊线 `test_fts_cap_prefilter_keeps_byte_and_char_boundaries`。
- **Swift 过滤与日期分组按天缓存**：`filterMatches` 与 `currentDisplayMemo` 用 `Calendar.dateInterval(of: .day, for:)` 缓存当天判断，不再逐行调 `DayGroup.label` / `isSameDay`（10k 行 23→0.25ms / 5.8→0.17ms）。

## 两阶段图片捕获与内存治理

Phase 1 同步 hash + 缩略图（fit 进显示框 920×200px = 460×100pt @2×）后排队。Phase 2 异步编码完整 PNG，提交 SQLite 后发布条目和 db_id。SQLite 返回实际淘汰的行号，内存快照按这些行号移除条目。

- **缩略图尺寸 = 行显示框（0.105.1 修复扁长图模糊）**：旧规则是「最长边压到 300、短边托底 max_dim/5、长边再 cap 900」，但 Swift 显示端又无条件按最长边 160px 重采样，把托底彻底抹掉。扁图（如 3000×100）被解成 160×5 后按 ~460pt 行宽绘制，放大 ~5.75× ——这就是「越扁越糊」。现改为两端共用同一**矩形框** `THUMB_BOX_W×THUMB_BOX_H`(920×200)：Rust `thumbnail_target_dims` 按框做等比 fit 生成存储 blob，Swift `RowThumbnailBox` 按当前 screen scale 计算框并把 fit 换算成 ImageIO 的唯一 long-edge 参数（`bound(for:)`）。**轴是宽/高，不是长/短边**：按长/短边匹配会让竖图被 920 那一侧兜底而纵向溢出（实测 1362×1774 → 200×260 超出 200 高）。实测（真库副本 137 行）：3000×100 由放大 5.75× → 1.00×，1920×1080 由 2.22× → 1.00×。存储端常量与 Swift 端必须同步修改。**0.110.6 起**行内显示框随图片行收紧为 460×46pt（Swift `RowThumbnailBox` 解码上界 920×92px @2×）；存储 blob 仍是 920×200px，仅作为上界、无需迁移。悬停气泡另走 `previewImageAsync` 的 800px 预算，与行缩略图缓存相互独立。

- **缩略图迁移的内存纪律（0.105.1，踩坑记录）**：user_version 3→4 会把历史缩略图按新显示框重编码。首版实现有三个内存错误，均实测定位（真库副本 137 行，release，`/usr/bin/time -l` 峰值 RSS）：
  1. 用普通 `decode_png`（`load_from_memory` + `to_rgba8` 拷贝）解码全分辨率 PNG，绕过了本仓库对大缓冲的 madvise 契约（claim / mark reusable / 池化）——峰值 **323MB**，而该 pass 为 no-op 时仅 19MB。
  2. 每行 `SELECT png_data` 都新建一个 4–7MB `Vec`，137 行不同尺寸的分配让 malloc 产生大量 large 块；释放后因未被标记而滞留（`Malloc Large (Reusable)` 实测 132MB）。
  3. 借用了捕获管线的单槽解码池 `ImageDecodeBuffer`——一个一次性启动 pass 把迁移尺寸的缓冲留在池里整个会话，并且让 `backend::test_image_decode_buffer_pool_lifecycle` 稳定失败（8/8，与 `--test-threads=1` 无关，是跨测试对进程级池的耦合）。
  修法：迁移自带 caller-owned 的可复用 blob/scratch（两者 end 时显式 `mark_pages_reusable`）、编码产物走 `MarkBlobReusableOnDrop`、**按源尺寸降序遍历**（让可复用缓冲一次到达高水位后被复用，而非随行尺寸来回 ratchet；仅此一项就把峰值 156→79MB）。最终：峰值 **79MB**、稳态回落至与 no-op 相当（~9–18MB vs ~8.7MB）。**教训：任何遍历全库大 blob 的 pass 都必须自己持有缓冲并显式归还，且顺序会影响峰值。**

- **有界背压（0.99.25-dev）**：单 worker + 单槽 `sync_channel`（`IMAGE_PHASE2_QUEUE`），编码跟不上时捕获线程在 `send()` 上显式阻塞——原 `thread::spawn` 每张图片一个线程、各自持有全分辨率 RGBA，复制速度快于编码时在途线程无界堆积，清理阈值管不住它，是「后台内存随使用时长增长」的根因之一；单槽上限 = 常驻在途最多 2 张全分辨率图（编码中 1 + 排队 1）。

### 内存治理（0.99.10）

1. 启动不做基线剪贴板读取——monitor 的 changeCount seed 已防止重启重复捕获，删除该读取消除了每次启动解码当前剪贴板图片的 ~65MB 滞留（`clipboard_init_with_threshold_and_favorites` 曾用 arboard 解码，实测空剪贴板启动 15MB vs 截图在板 93MB）。
2. 图片捕获不走 arboard（其 macOS 实现只读 `public.tiff`，22.5MB/张），改由 `macos::pasteboard_image_data()` 按 PNG→TIFF→JPEG→GIF→WebP→BMP 顺序取第一个存在的全分辨率表示（只按类型优先级，不比较各表示的体积）（截图 PNG 仅 ~1MB）+ `image` crate 解码（CFData 释放后大块滞留 OS 不回收——实测 `malloc_zone_pressure_relief` 对之无效，故无此调用）。
3. rgba 以所有权移入 Phase 2（零拷贝，原 `to_vec()` 16MB/张）。
4. Phase 2 编码输出复用全局 scratch（`backend::ImageEncodeScratchGuard`，跨捕获保留容量，消灭每次 8MB 倍增 realloc 链；RAII drop 时若容量超过 64MB 保留上限则整池归还——一次超大图编码不得把峰值容量钉到进程退出）。

### madvise / claim 契约（0.99.17-dev 起，改任何大缓冲路径前必读）

空闲池页标记为可回收：解码池与编码 scratch 在归还池时 `madvise(MADV_FREE_REUSABLE)`（acquire 时 `MADV_FREE_REUSE` 认领）——macOS 上 freed 大块页不归还 RSS 是硬事实（实测 free/MADV_FREE/MADV_DONTNEED/malloc_zone_pressure_relief 对 `phys_footprint` 全部无效），`FREE_REUSABLE` 是唯一让页停止计入 footprint 的机制（purgeable 内存的底层实现）；两池都是「使用前全量重写」的缓冲，内核回收/清零空闲页无害。安全前提：仅标记页对齐且 ≥1 页的 mmap 大块（malloc large zone 独占页，实测本机 ≥16KB 的 malloc 分配全部页对齐），小对象共享页绝不标记。

**claim 契约（malloc 复用陷阱）**：被标记的块释放后会被 malloc 原样复用给下一次任意分配，复用后的页仍处可回收状态——不计数但可随时被内核回收（实测重写后 footprint 仍不回升），live 缓冲若落在其上会在内存压力下花屏/读零。因此**任何可能复用标记块的大缓冲在写入/读出前必须 `claim_pages`**：池 acquire ✓、`vec_to_raw` 交 Swift 前 ✓、预览 delivered 缓冲分配后 ✓、`resize_rgba` 的 tmp/out 分配后 ✓、rusqlite blob 读取后（预览 png / paste / undo / 迁移）✓、`pasteboard_image_data` 的 to_vec 后 ✓、快照 rows 交 Swift 前 ✓。

**释放侧对称（0.99.26-dev）**：claim 过的大缓冲释放前必须 `mark_pages_reusable`，否则脏页滞留 footprint——paste/undo 的 DB blob、`pasteboard_image_data` 原始字节、大文本 String（`load_text_by_db_id` 源头统一 claim）分别由 `MarkImageBlobsReusableOnDrop`/`MarkBlobReusableOnDrop`/`MarkStringReusableOnDrop`（backend.rs）守卫覆盖全部返回路径（原文此处写作 `MarkEntryBlobsReusableOnDrop`，该类型不存在，已按实际守卫名修正）。实测 A/B：捕获 2880×1800 截图后旧构建后台 79.6MB 永久钉住，新构建峰值 48.4MB → 空闲 28–32MB 稳定、连续捕获零累积。

**init 失败分级（0.100.12-dev；0.105.4-dev 扩展为 1/0/-1/-2，详见「init 失败分级（0.105.4-dev）」）**：`clipboard_init_with_threshold_and_favorites` 返回 1/0/-1/-2——`-1` 仅在 `SQLITE_CORRUPT`/`SQLITE_NOTADB` 时返回，表示永久性失败；Swift 侧收到 -1 置 `databaseCorrupt`、停止 5s 重试循环，弹 NSAlert「备份并重建 / 退出」，热键按下也会重弹该对话框而非显示空列表。`clipboard_recover_corrupt_db` 把 `history.db{,-wal,-shm}` 整组改名为 `history.db.corrupt-<secs>{,-wal,-shm}`——WAL/SHM 必须一起移走，否则旧 WAL 会回放到新库上再次损坏。仅在 init 返回 -1 后调用（此时无 backend 持有连接）。

**单实例检查时机（0.100.12-dev）**：SwiftUI 在任何 `NSApplicationDelegate` 回调之前就求值 `MenuBarExtra` body，`HotkeyManager.shared` 随之注册 Carbon 热键；因此单实例检查放在 `applicationDidFinishLaunching`/`WillFinishLaunching` 都太晚——重复实例会先注册热键，导致主实例（或自身）报 `-9878 eventHotKeyExistsErr`。现放在 `App.init()`（`AppDelegate.terminateIfDuplicateInstance`），实测重复实例在 `HotkeyManager init started` 之前退出。Carbon 注册遇 -9878 退避重试 5 次（0.5s 递增），耗尽后若 `AXIsProcessTrusted()` 为 false（NSEvent 兜底同样失效）才弹提示。

**池缓冲禁止 realloc 增长 + 失败不入池（0.100.11-dev）**：实测（244 次 EINVAL 日志 + 现场复现）libmalloc 就地扩展大块时会把旧映射与新页拼接为多 vm_map entry，拼出的映射对 `MADV_FREE_REUSABLE/REUSE` 报 `Invalid argument`；旧实现忽略返回值并把该块原样收回池，导致一次偶发失败后**整个进程生命周期内解码/编码池的 madvise 全部失效**（40MB 脏页常驻，「大图后内存不回落」的根因）。契约：① `decode_png_rgba8_into` / `encode_png_into` 在容量不足时整块 `Vec::with_capacity` 新分配（首次分配永远是单一映射）而非 `resize`/Cursor 倍增；② `mark_pages_reusable`/`claim_pages` 回传 `bool`，标记失败的缓冲不入池、认领失败的缓冲弃用不写入。验证：1.9MB→48MB→192MB 三级增长零失败，峰值 232MB → 空闲 42MB。

`claim_pages/mark_pages_reusable SKIP unaligned` 日志（rusqlite 读出的 18-25KB 缩略图 blob 从小区块原地增长、基址非页对齐）为良性：小 zone 共享页从未被标记，跳过即正确行为。

- **大块内存交给分配器（0.116.1-dev）**：`src/alloc.rs` 的 `#[global_allocator]` 把 Rust 侧 ≥1MB 且 align ≤4096 的分配直接走 `mmap`/`munmap`（16KB 粒度，小分配仍走 System）；`open_db` 在首次 `Connection::open` 前通过 `sqlite3_config(SQLITE_CONFIG_GETMALLOC/MALLOC)` 包装 SQLite 的 C 分配器，≥1MB 块在 `xFree` 前 `mark_pages_reusable`、`xMalloc` 后 `claim_pages`，`xRealloc` 跨阈值时改走 malloc+copy+free。这样 `image` crate 中间缓冲与 SQLite 载荷拷贝释放即离开 footprint，不再依赖逐个调用点手写 claim/mark。原型探针：5K TIFF 8 次捕获 footprint 89→171MB 变 8.2→8.3MB，JPEG 79→237 变 14.0→14.4MB，5K RGB-TIFF 峰值 232→90MB。现有 claim/mark 保留（对 mmap 分配仍合法）；`test_large_allocation_satisfies_claim_and_mark_contract` 与 `test_large_realloc_preserves_contents_across_threshold` 为绊线，SQLite 钩子用 `cargo test --lib sqlite_allocator_hook_installs_and_roundtrips_large_blobs -- --ignored` 在干净进程验证（必须早于任何 SQLite 调用）。

### 预览解码（0.99.17-dev）

预览解码走 Rust 而非 ImageIO：ImageIO 的缩略图解码把全分辨率解码 + 缩放结果留在 malloc 区永不归还（实测 8 个已释放的预览解码缓冲以 `MALLOC_LARGE (empty)` 形态滞留 ~47MB——正是「预览关闭后内存不回落」的根因）。`clipboard_decode_preview_by_db_id` 用与捕获管线相同的编解码路径（RGBA8 PNG 快路径 + 通用回退）解码并降采样到 ≤max_dim，所有中间缓冲归还时标记可回收；交付给 Swift 的是**恰好 w×h×4 的独立缓冲**，分配后即 claim。Swift 侧 `ImageDecode.previewImage` 用 `CGDataProvider(dataInfo:data:size:releaseData:)` 包成 CGImage，`PreviewBufferBox` 经 `Unmanaged.passRetained` 挂 dataInfo——CGImage 的视图与缓存引用全部释放后，回调触发 box deinit → `clipboard_preview_buffer_release`（标记可回收 + dealloc）。**交付缓冲只能经 `clipboard_preview_buffer_release` 释放，绝不能用 `clipboard_free_bytes`（两者 Layout 不同）。**

**关闭路径强制释放（0.99.25-dev）**：`PreviewWindow.close()` 先 `hostingView.rootView = AnyView(EmptyView())` + `hostingView = nil` 再 `contentView = nil`——contentView 不是唯一持有者，窗口自身强持有 hostingView，其 rootView 上的 `PreviewContent.image` 不拆会随窗口存活到下次打开；配套 `onDisappear { image = nil }` 兜住任务取消间隙。

**预览缓存按弹窗会话释放（0.111.16-dev）**：0.111.1 引入的 `ImageDecode.previewCache` 同时缓存 800px 气泡和大预览（当时 8 项 / 24MB 预算；现为 2 项，`ImageDecode.swift` `countLimit = 2`），原来跨会话保留，导致关闭视图仍不释放交付缓冲。现在 `HistoryPopupWindow.show()` 新建会话、实际 `close()` 结束会话并清空；关闭动画反向打开不结束会话。缓存和 UUID 会话标识均在 MainActor，排队与后台解码完成后分别检查会话身份和 `Task.isCancelled`，检查到缓存写入之间没有 await。Rust 解码仍在 detached task，释放仍走原有 `PreviewBufferBox → clipboard_preview_buffer_release`，没有改 madvise/claim 契约。列表缩略图缓存保持跨会话复用。

2026-11-12，34 条真实运行库、同一组 8 张图片、正式签名 release 构建，未开 MallocStackLogging：

- 修改前（0.111.15-dev）关闭后仍有 2 个交付缓冲，合计 **20.06 MiB**；修改后（0.111.16-dev）相同路径关闭后 **0 个**。随后 8 轮「打开弹窗 → 预览同一图两次 → 关闭」全部完成，每轮只有一次解码，4/8 轮后的 heap 均为 0 个预览缓冲；快速切图产生的 2 次 cancelled 加载结束后仍为 0。
- `Writable regions` 的 written / resident：旧进程八图关闭后 **161.6 / 155.2 MiB**；新进程八图关闭后 **164.6 / 170.5 MiB**，再经过 4 / 8 轮为 **118.8 / 124.3**、**96.7 / 100.3 MiB**。释放后的页可以继续驻留，新进程八图后的 `Malloc Large (Reusable)` resident 为 97.4 MiB。两个进程热身历史不同，这些整进程数字不能直接当成改动的 RAM 节省量；直接证据是活预览缓冲归零及 release 日志。
- 同次弹窗内再次预览：8 次 `preview.image_load` 中位 **0.021 ms**（0.017–0.027 ms）；跨会话重新解码同一图：中位 **35.44 ms**（31.16–44.12 ms）。初次遍历八图的加载中位 **31.79 ms**，最慢 **117.38 ms**。该埋点是加载任务开始到图像写入视图状态，不含屏幕扫描输出。
- 相同八图遍历的 Rust 解码中位：修改前 28.17 ms（7 次，另一次命中旧缓存）；修改后 28.51 ms（8 次）。随后八轮的列表缩略图为 **64 次命中 / 0 次未命中**。前后 Perf 仪表均通过全部门禁。
- `bash scripts/check_preview_session.sh` 用受控解码时序运行 8 轮，覆盖缓存复用/关闭失效、排队时关闭、旧解码跨到新会话、任务取消；它是并发回归检查，真实路径内存与延迟证据来自上面的 GUI 实测。实测结果汇总于本节。

**imageops::resize 陷阱**：`image` crate 的 `resize`（CatmullRom/Lanczos3）内部经 `Rgba32FImage`（width×height×16 字节）中转——2940×1846→2048 预览一次分配 60.5MB f32 缓冲且释放后永不归还（malloc_history 定位）；预览路径与捕获 Phase 1 缩略图（0.99.26-dev，`create_thumbnail_fast`）均改用自研两遍 CatmullRom u8 resize（`image::resize_rgba`，水平过渡带标记可回收，直通 alpha 不预乘），缩略图尺寸逻辑（`thumbnail_target_dims`）不变。GIF blob（`out_is_gif`）仍走 `NSImage(data:)` 保动画（历史存量，现行存储一律 PNG）。

- **缩放权重预计算**：`stream_resize_preview_into` 的 Catmull-Rom 水平权重按输出 x 预表、垂直权重每输出行只算一次（与旧实现逐字节一致，`test_stream_resize_preview_matches_full_decode`）；2880×1800→2048 实测 63→20ms，5120×2880→2560 140→71ms。

### 内存基线的真相（勿再追查）

干净进程空闲 19MB → 弹窗开 +20MB → 关闭后一次性保留 ~17MB 不再回落，**绝非泄漏**——heap 证实无 `MALLOC_LARGE` 残留、连续多会话零累积（37→42→39→38MB 噪声内恒定）。构成 = 框架一次性热缓存 ~7MB（字体/字形位图/类元数据/SwiftUI+AttributeGraph 表/CoreSVG）+ malloc 小 zone 游离脏页高水位 ~6-10MB。实测 macOS 无任何机制回收小 zone 这部分（`malloc_zone_pressure_relief` 两种时点、空页延迟自回收全部无效）——~36-40MB 是此 SwiftUI app 的稳定底线。另有两点上限：撤销栈（0.109.2 起改为软删除侧表，**删除不写载荷行**——实测删 34 条 `written` +0KB、撤销 +32KB、连续 3 轮零累积，详见「捕获正确性」的 undo 条目）、缩略图 NSCache（countLimit 120 / 8MB；0.105.2 修越扁越糊后 cost 改按真实解码尺寸，4MB 曾把容量从 ~40 张压到 ~13 张、比单屏密集区还小，导致方向键滚动时反复解码闪烁，实测一次全遍历 5416 次解码 → 8MB 时 141 次）。**该缓存弹窗关闭时不再清空（0.106.2-dev）**：清空让每次打开都冷启动，首屏行先渲染占位符再换图。实测（同一真库、12 次真实开合、perf 仪表全门禁 VALID）：命中率 0%→92%、解码 24 次→2 次、每次打开首 250ms 的占位闪烁 2 行→0 行；内存不变（M1 弹窗打开 37.2MB→37.2MB、M4 33.0MB→34.3MB，均在噪声内，见 `/tmp/mem_before.txt` 与 `/tmp/mem_after.txt` 的对照）。缓存本身仍有界，且 NSCache 会在系统内存压力下自动驱逐——保温只避免丢弃用户已经付过成本的工作，不抬高上限。清空只保留在真正使行失效的路径：清空历史、撤销删除、恢复备份（后者原先漏清，会按 db_id 画出恢复前的图，已一并修掉）。PopupHostingView 按会话生命周期重建，并在弹窗关闭时置空 contentView 与 popupHostingView，使整个 SwiftUI 视图图和图片引用按会话严格释放（0.105.7 彻底移除过时的跨会话复用分支）。

用户实测（0.99.17-dev 仪器化会话）：基线 39MB → 预览 2880×1800 大图 71MB（峰值 113MB 瞬时解码）→ Esc 关预览 46MB（立即回落 25MB）→ 关弹窗 44MB → 稳定 44MB。诊断日志覆盖每条路径：`preview_decode done` / `preview_buffer_release` / `decode_scratch drop … mark_reusable`。长会话 125MB 进程 = 44MB 稳态 + 大图解码峰值残留与框架侧会话增长 + 多会话滚动 churn——无预览链残留（撤销栈自 0.109.2 起为软删除侧表，删除不读载荷）。且该数中大部分页已被系统压缩出 RAM，footprint 仍把压缩页计为脏页，故不等于占用。

### 弹窗内存二次调查（2026-11-18，0.113.2-dev）

**结论先行**：53 → 60–65MB 的抬升不是泄漏，是「本进程最坏一次会话的峰值」被 malloc 小 zone 保留下来。行内容贡献开窗约 7MB、每次切换约 0.4MB，但**单点删除任何一个节点都无效**（实测 6 个变体全在噪声内），只有把整行内容整体掏空才拿到收益——所以这不是可以顺手优化的热点。

**观测污染（先记住这条）**：用 AX 驱动的点击/读树来测这个 App 的内存，会把增长放大约 **2.8 倍**。`sample` 抓到的栈：

```
NSAccessibilityEntryPointValueForAttribute → AccessibilityNode.accessibilityLabel()
  → AXSwiftUIDescriptionForSymbolName → AXNSLocalizedStringForLocale
    → CFBundleCopyLocalizedStringForLocalization → _loadLocTable
      → __CFBundleCreateStringsFromPlistData → _CFPropertyListCreateFiltered
```

每次 AX 查询都会把 SF Symbol 的本地化字符串表解析成上万个 `PropertyList.Element`。实测同一条路径：AX 点击 10 次切换 → plist 元素 +29,310、footprint 69MB；键盘驱动同样 10 次 → +10,441、63MB。**内存测量必须用键盘/真实输入，禁用 AX 自动化。**

**成本模型**（键盘驱动，`COPYATTACH_DATA_DIR` 隔离库对照，50/301/600 行）：

| 阶段 | footprint | 备注 |
|---|---|---|
| 刚启动 | 25–26MB | 与行数无关（50 行与 600 行同价） |
| 首次开窗 | 48–53MB | 一次性 +23~27MB：框架底座 + 行内容（约 7MB） |
| 每次过滤切换 | +1MB | 饱和值约 +10~12MB，与行数无关（只有可见行会被物化） |
| 关窗 | −2~3MB | live 36→16MB（对象确实释放），页不还 |

**二分结果**（每轮全新进程，`↑` 选中后 `→`×10 切换）：

| 变体 | 开窗 fp | 10 次后 fp | plist 增量 |
|---|---|---|---|
| 基线（完整行） | 53 | 63 | +10,441 |
| 去掉 `scrollTarget` 滚动重置 | 54 | 65 | +10,441 |
| 单 Section、无日期分组/吸顶头 | 54 | 64 | +10,931 |
| 去掉外层 `RowHoverDetector` | 52 | 63 | +10,483 |
| 去掉行内 4 个 `.animation` | 53 | 63 | +10,441 |
| 队列按钮内层 `RowHoverDetector` → `.onHover` | 53 | 65 | **+13,719→13,719（不累积）** |
| **行体换成纯 `Text`** | **46** | **52** | **+347** |

**保留的改动**：队列按钮的悬停检测从每行一个 `NSViewRepresentable` 改成 `.onHover`（少一个 NSView/行，切换时少约 11,000 个对象），行为等价、不改变 footprint。**行内容那 7MB 只能靠砍视觉拿到**（图标/缩略图/高亮文本/徽标/来源胶囊/选中背景/队列按钮），属于产品决策。


## 捕获正确性

- **db_id 不变量（幽灵条目根修，0.99.13）**：内存条目的 `db_id` 必须指向 DB 中该条目的行，且赋值必须按内容身份匹配、绝不按头部位置——文本捕获曾用 `hist.get_mut(0)` 无条件写头部条目：并发 select-and-paste/undo 在锁间隙把别的条目移到头部时，本次捕获条目 db_id 保持 0（列表可见但无法预览/粘贴/删除被拒），头部条目被指向他人行，后续删除会误删该条目的行（symptom：DB 主表+FTS 双查无此文本、entry_id 连续缺失）。修复：写库统一走 `history::publish_persisted_entry`——按内容保留身份（`preserve_history_identity`），再用该次 INSERT 返回的 row_id 写 db_id 并按 (timestamp, row_id) 插入（与图片 Phase 2 对称）；回归测试 `test_out_of_order_image_commit_keeps_snapshot_and_database_in_sync`、`test_persist_row_id_points_at_history_row` 覆盖乱序提交与行号回填。配套：Rust eprintln 此前被 launchd 丢弃——AppDelegate 启动 `dup2` stderr → `/tmp/copyattach_debug.log`，Rust 侧失败从此可见。
- **db_id 写穿的锁契约（0.101.8-dev）**：任何「写 DB 行 → 把行号写进内存条目」的路径必须**持 DB 锁跨过内存写**。粘贴路径曾是唯一例外（`persist_entry_to_db` 提交后释放 DB 锁、再单独 `add_to_history`）：同内容并发写者（monitor 捕获 / 图片 Phase 2——两者都被粘贴的 DB 锁挡住，粘贴一释放就立刻拿到锁）可在两步之间 INSERT 新行、去重掉粘贴刚写的行，其按 hash 的赋值先写进内存，随后又被粘贴迟到的内存写穿用**已删除**的行号覆盖 → 内存条目指向不存在的行（列表可见、预览/粘贴/删除全失败，DB 侧留一行孤儿）。窗口极窄（仅当粘贴线程在 DB 解锁与 history 加锁之间被抢占时才成立），故表现为「偶发一次、长期不复现」；8/30 的 db_id=1153 幽灵条目即此。四类写者（文本捕获、图片 Phase 2、undo、粘贴）现全部满足该契约。
- **删除路径的身份移除（0.101.9-dev）**：`clipboard_delete_by_id` 的「DB 删行 → 内存移除」两步之间不持锁，而 `add_to_history` 会保留重捕获条目的 entry_id——期间同内容被再次复制时，新捕获条目继承了被删条目的 entry_id，step 5 按 entry_id 的 retain 会把它一并删掉（列表里刚复制的内容消失、DB 留一行孤儿，重启后才回来）。修复：移除条件改为 (entry_id, db_id) 双重匹配（`history::remove_deleted_entry`）——被删的行号才是「被删条目」的身份，重捕获已指向另一行；3 个回归测试覆盖并发重捕获/正常删除/无匹配 no-op。刻意不做「先移出内存再删 DB」的重排：失败路径会让条目在列表里闪现后回来。
- **Suppress re-capture**：select_and_paste 先通过 `pasteboard_event_lock` + `pending_self_write` 标记自身的粘贴板写入，监控线程发现匹配的 changeCount 时跳过。不依赖内容比对。
- **HISTORY_REVISION**：去重时条目数不变但顺序变了——UI 通过此计数器感知「需要刷新列表」而不仅仅是 count 变化。
- **undo 删除（软删除，0.109.2 起）**：通过 `clipboard_last_restored_id()` 精确定位恢复项，避免监控线程插入竞争。撤销栈**由数据库派生**（`clipboard_deleted` 侧表），没有内存栈与临时文件：深度受保留期 `UNDO_RETENTION_SECS`(7 天) + 可配置上限约束。上限是单个 i64（`clipboard_meta.undo_budget_bytes`，键名沿用）：`>0` 字节预算、`<0` 条数上限（`-N`）、`0` 不限制；默认 `-1`（1 条），设置页可选「1 条 / 16MB / 64MB / 256MB / 不限制」。`purge_expired_deleted_rows` 执行这两项清理（启动一次 + 每次删除后一次），**上限作为参数传入**而不是从全局读——两个调用方必须共用同一策略，参数化也让 DB 级测试不必依赖 backend 单例。
  - **淘汰必须在删除前告知**：`pending_undo_evictions` 预测「如果现在删掉这一条，会挤掉几条更早的撤销项」，`clipboard_undo_eviction_preview` 把它暴露给 Swift。**只能事前算**：一旦删除执行，被淘汰的行已经被 sweep 删掉，事后无从报告。预测与真实 sweep 在字节模式下共用同一个 `collect_evictions`（都按 `deleted_at` 升序累积到 excess 覆盖为止），条数模式下预测用 `count_deleted_rows(cutoff)+1-cap`、sweep 用 `collect_item_evictions` 取最早的 `depth-cap` 条，两者由 `test_ffi_delete_obeys_the_item_limit` 钉住。预演本身在删除热路径上（每次删除一次查询 + 一次行载荷计价）：`bench_side_table_growth` 实测（debug 单测，release 只更快）0.014 ms（侧表 0 条）→ 0.25 ms（300 条 / 60 MB）→ **2.0 ms（2400 条 / 481 MB）**，远低于一帧。
  - **恢复备份必须清空侧表**：侧表按 `clipboard_deleted.row_id == clipboard_history.id` 寻址，而覆盖恢复会按归档自己的 id 重写 `clipboard_history`。残留侧表行因此指向一条**不同的、刚恢复的**条目——实测（先导出备份 → 删除一条 → 恢复该备份）被删条目在恢复后直接不可见，⌘Z 还会把它硬删掉去复活恢复前的旧行。所以覆盖恢复与 `clipboard_clear_history` 都在同一事务里清空 `clipboard_deleted`。
  - **磁盘回收（incremental auto-vacuum）**：SQLite 删除行只把页放进 freelist，文件不会自动缩小。`open_db` 设置 `PRAGMA auto_vacuum = INCREMENTAL`，旧库由 `convert_to_incremental_auto_vacuum` 转换；启动时 `spawn_compaction_if_fragmented` 在后台（freelist ≥ 1024 页）按每批 1024 页调用 `reclaim_free_pages` 持续回收，freelist ≥ 10000 页且占比 ≥ 20% 的旧库先转 incremental。失败只记日志、下次启动重试——压缩是优化，没有任何不变量依赖它成功。
  - **为什么是侧表而不是 `clipboard_history` 上的列**：`UPDATE clipboard_history SET deleted_at=?` 必须重写整行，图片行的 PNG+缩略图 blob 会被 SQLite 读出来再写回。实测（34 条 demo 库、3 张 ~4MB 截图）删除 34 条后 `Writable regions` 的 `written` 涨 **24.7MB** 且 `PRAGMA shrink_memory` 不回落；改成侧表后同样操作 `written` **+0KB**（`resident` 也只 +96KB）。侧表一行是 3 个整数，删除永不触碰载荷行。
  - **撤销路径的内存**：读回一条载荷（`claim_pages`）→ 插入新行（`insert_entry_to_db`）→ `delete_matching_entry` 去重 → 删掉旧行与侧表行 → 按 `was_favorite` 恢复收藏。`DeletedBody` 的 `Drop` 对每条退出路径都 `mark_pages_reusable`。实测 34 条全撤销：`written` **+32KB**，`resident` +28MB 但全部落在 `Malloc Large (Reusable)`（可回收、不计入 footprint），再连做 3 轮删除/撤销 `written` 恒定 352K（零累积）——即一次性解码高水位，不是泄漏。
  - **撤销用「插入新行 + 删旧行」而不是「清标记」**：列表按 `timestamp` 排序，恢复的条目必须像「刚用过」一样排到顶部；而插入路径自带 dedup + trim，所以「删除期间同内容被再次复制」会收敛成一行（旧实现不去重，撤销后重启会看到两行重复）。
  - `clipboard_clear_history` 与备份覆盖恢复仍是硬删（含侧表行），因为两者的确认框都明确承诺「无法撤销」；备份导出会先从 `VACUUM INTO` 的快照里剔除已删除行，避免把撤销候选写进归档。

## 粘贴

- **select_and_paste 流程**：先查 accessibility 权限（`macos::check_permission`），未授权直接 return 0 且不动剪贴板——Cmd+V 无权限必然失败，先覆盖用户剪贴板只会毁掉其内容（临时 PNG 60s 后被 TTL 清理成死路径），且旧逻辑 fall-through 返回 1 被 Swift 误判为粘贴成功并关闭弹窗 → 查 history（by entry_id）→ DB 加载 png_data（加载失败显式 return 0 + 日志，不用内存副本兜底）→ 写系统剪贴板（设 pending_self_write）→ DB write-through → move entry to top → sleep 50ms → Cmd+V。
- **图片粘贴走唯一的文件路径模式**：图片一律先写入 `$TMPDIR/CopyAttach/Paste/` 临时 PNG，剪贴板只放 `public.file-url`（Finder「复制文件」同款约定，`macos::set_pasteboard_file_url`）再 Cmd+V——终端将其翻译为路径文本，TUI Agent 直接消费，聊天/笔记类 app 粘贴为文件；不区分终端与非终端，无开关。
- **⌘V 必须在弹窗让出 key window 之后发出**（0.103.3 修复）：粘贴拆成两阶段 FFI——`clipboard_prepare_paste_by_id` 只写剪贴板并返回目标 pid，`clipboard_send_paste(pid)` 只发 ⌘V；Swift 侧在两者**中间**关闭弹窗。原因是弹窗是 `canBecomeKey=true` 的 nonactivating panel，**不需要本应用在前台就能持有键盘焦点**，而它只在 `close()` 里 `makeFirstResponder(nil)`。此前单阶段流程先发 ⌘V、之后才走 `close()`，实测 7/7 次都是「⌘V 已发出而 `popupKey` 仍为 true」；微信一类应用会用自己当时的 key window 解析这次粘贴，于是**短文本**（用户操作快、50ms 焦点交接余量被吃掉）间歇性丢粘贴。修复后实测 8/8 次 `popupKey=false`，微信恢复正常。改这条路径时注意：`appActive=true` 是这类 agent app 的正常状态（预览会 `NSApp.activate`），**判据是 `popupKey` 而不是 `appActive`**。
- **粘贴目标 pid 不变式**：Cmd+V 用 `CGEventPostToPid` 投递给 `source_app.pid`（`clipboard_set_source_app` 由 Swift 事件驱动更新：`NSWorkspace.didActivateApplicationNotification` + 启动时种子值——0.99.11 起不再 0.3s 轮询，每次 `NSRunningApplication` 属性访问都触发 LaunchServices 同步 XPC，实测 10 小时轮询在 LS 客户端累积 ~115MB）。该 pid 必须是用户打开弹窗前的 app，绝不能是 CopyAttach 自身。预览窗口通过 `NSApp.activate(ignoringOtherApps:)` 真实激活才能收到捏合手势（LSUIElement agent 在 nonactivating panel 上浮期间从不收到 applicationDidBecomeActive，`NSApp.isActive` 误报 true），这会让 agent 成为前台应用——`updateSourceApp()` 检测到自 pid 时直接跳过覆盖，保留上一应用为粘贴目标。

- **粘贴置顶原地改时间戳**：`touch_history` 且 `db_id != 0`、`now` 严格大于最新活行时间戳时，改用 `UPDATE clipboard_history SET timestamp = ?`（`touch_entry_timestamp`），不再删行重插。行号与 `entry_id` 不变 → 缩略图/预览缓存继续命中、FTS 不重建、WAL 不重写整张 PNG（6.5MB 图约 21ms→3ms、11.8MB→10KB）。同秒并列或时钟落后时返回 `None` 走原插入路径，保证排序与旧行为一致且不产生未来时间戳；UPDATE 未命中则记录日志并中止，不静默 fallback。

## 原生拖拽

- **文本只广播纯文本 UTI**（0.103.2 起）：此前文本走 `NSItemProvider(object: NSString)`，实测注册类型只有 `public.utf8-plain-text` 一个，落点的**并集**也只有 `public.utf8-plain-text` + `NSStringPboardType`。接收方各自按不同 UTI 过滤：思源笔记一类匹配 `public.plain-text`，因此旧实现下直接拒绝这次 drop，表现为「松手毫无反应」;而微信/QQ/Typora/VSCode 恰好匹配 `public.utf8-plain-text` 所以一直正常。现在注册 `utf8PlainText / plainText / text`，全部用**构建期已备好的 `Data`**（避免接收方在 `draggingEntered:` 期间等异步 provider 回调）。写入真实拖拽剪贴板 `Apple CFPasteboard drag` 后实测，系统会把它们**自动展开成完整的原生表示集**（含 `NSStringPboardType`、`public.utf16-external-plain-text` 等）。图片仍走临时 PNG 文件 (`public.file-url`)。
- **富文本 UTI（`public.html` / `public.rtf`）与 VS Code 聊天框互斥**（0.104.2 → 0.104.4）：只要拖拽板上出现 `public.html` **或 `public.rtf`**，Chromium 就会把它变成 web 侧的 `text/html`——它会把 RTF 转成 HTML 再填进 `drop_data.html`，源码注释即「Get HTML. If there's no HTML, try RTF.」（`content/browser/web_contents/web_drag_dest_mac.mm`；剪贴板路径同规则见 `ui/base/clipboard/clipboard_mac.mm` 的 `GetAllAvailableFormats`）。而 VS Code Copilot 聊天输入框把**任何**带 `text/html` 的拖拽判定成 URL 附件（overlay 文案「将 URL 附为上下文」；源码 `chatDragAndDrop.ts` 的 `guessDropType` 只认 `text/html`，`getDropTypeName(HTML)` 返回 `'URL'`；松手时只从 `text/uri-list` 提取图片 URL，普通文本拿不到附件，同时 `DragAndDropObserver` 在 dragover 已 `preventDefault`，于是文本也不落）。**实测教训**：0.104.2 只删了 `.html`、保留 `.rtf`，真实拖拽仍显示「将 URL 附为上下文」——证明 RTF 同样会触发 `text/html`；0.104.3 把 `.rtf` 一并删掉，VS Code 恢复，但思源笔记 / Typora 又收不了（它们只认 `text/html`）。反向排查线索：落点若显示「Attach URL as Context」，即说明这次拖拽带了 `text/html`。
- **拖拽板类型在同一拖拽内不可切换**：类型在拖拽开始即固定，且 Chromium 只在 `draggingEntered:` 读一次并缓存（`draggingUpdated:` 复用 `_dropDataUnfiltered`，不重读）。所以「拖到 VS Code 时临时摘掉 html」这类动态方案不成立——必须在拖拽开始前决定风味。
- **按「唤起弹窗时的前台 App」选拖拽风味**（0.104.4）：因为上面两条，同一份拖拽表示无法同时满足「VS Code 聊天框（不能有 text/html）」与「思源/Typora（必须有 text/html）」。零默认即纯文本（`utf8PlainText / plainText / text`）；`ClipboardBackend.richTextDragAppBundleIDs`（UserDefaults `RichTextDragAppBundleIDs`，默认 `org.b3log.siyuan` / `abnerworks.Typora`）里的应用加挂 `html / rtf`。判定用 `sourceAppBundleID`——即 `updateSourceApp` 记录的前台 App；弹窗是非激活面板，所以它保持为「用户唤起弹窗之前所在的应用」，不会被本应用覆盖（本应用自己会被显式跳过）。设置「功能 → 富文本拖拽应用」可增删该列表。
- **调试拖拽时的剪贴板名陷阱**：拖拽进行中的剪贴板叫 `Apple CFPasteboard drag`，遗留名 `NSDragPboard` 在现代 macOS 上**始终为空**——用后者去读会得到「拖拽没数据」的假象，实测踩过这个坑。
- **已知不修**：`chat.deepseek.com` 的输入框拒绝所有外部文本拖入（同页面其他站点的输入框正常，访达原生拖拽同样进不去），属于该网站的落点行为，不在本应用职责内。
- 窗口拖动区限制为 PopupHostingView 外 3pt 边框，避免行拖拽误触窗口移动。
- 拖拽结束检测用 `NSEvent.pressedMouseButtons` 轮询（40ms Timer，注册 `.common` + `.eventTracking` 双 run loop 模式）——拖拽期间 run loop 处于 `NSEventTrackingRunLoopMode`，global/local monitor 收不到 mouse-up（官方文档确认），Timer 是可靠信号。
- **拖拽在途弹窗智能停车**（`tickDragParking`，与松手检测共用 40ms tick）：按屏幕 45%:10%:45% 分区，鼠标在右侧 45% 时弹窗停靠左边缘、左侧 45% 时停靠右边缘，中间 10% 为死区不动；同侧小幅晃动不触发横跳。`park(at:)` 用 `animator().setFrame`（无边框 NSPanel 上 `setFrameOrigin` 静默不动画）；`tickParkingSlide` 侦测 CA 事务停顿（事件跟踪模式下帧动画可能卡死，3 tick 无位移即 `setFrameOrigin` 直接落位）。拖拽结束时开关关闭走 `restoreFromParking()` 滑回居中；`show()`/`close()`/`completeItemDrag` 均 `resetDragParking()`。
- 开关「连续拖拽」（`ContinuousDrag`，默认关）：关闭时拖拽结束直接 `close()`——与 Esc 相同路径，无动画、无 completion 依赖；开启时保持弹窗、必要时 `restoreFromParking()` 滑回居中，等下一次外部点击再关闭。

- **drop 会“选中”刚插入的内容，批量投递必须绕开这一点**（0.108.4）：把首条作为拖拽载荷送出、其余条目用合成 ⌘V 补发时，接收方会选中 drop 插入的那段内容——紧随其后的第一个 ⌘V **替换**了它。实测：TextEdit 收到 9 字节文本后 AX 选区为 `loc=0 len=9`（内容瞬间被下一条覆盖，最终文本里首条消失）；图片同样中招（一次拖两张 PNG，最终 TextEdit 只有 1 个附件）。因此批量拖拽的载荷是**空占位**，所有条目（文本与图片一视同仁）都由派发器逐条粘贴；单条拖拽路径完全不变。
- **队列 1 项也走派发器**（0.111.5）：`BatchDragController.begin` / `BatchDispenseRunner.start` 的门槛从 `count > 1` 放开到非空。原因是存在**根本不接受文本 drop** 的落点：VS Code 终端（`workbench.desktop.main.js` 的 `T2t.onDrop` 只读 `Terminals` / `ResourceURLs` / `Files` / `dataTransfer.files`，没有 `text/plain` 分支；xterm.js 上游不实现文本 drop），单条拖拽在那里是 no-op，把该项加入队列再拖才送得进去。实测：队列 1 项拖到 Ghostty `sent=1/1`、拖到 VS Code 终端 `sent=1/1`，文本均落位。
- **落点解析：AX 顶层元素是权威，“前台应用 + 几何”已被实测否掉**（0.108.4 修正）：旧判定在「前台是 Finder、TextEdit 的可见窗口在 (1200,300)」时只查 Finder 的窗口（161..1081），直接判定无目标——用户拖到可见的 TextEdit 什么都不会发生（本次在同一台机器复现；旧代码的日志只会留下 `no drop target`，不给用户任何提示）。改为在弹窗外调用 `AXUIElementCopyElementAtPosition`：它返回落点处**顶层**元素的 owner pid（实测该点返回 TextEdit 的 `AXTextArea`；同一屏幕其它点返回 Ghostty/Arc，与肉眼可见的窗口一致）。菜单栏、非 regular app、AX 无元素一律拒绝并明示。AX 在自家 SwiftUI opaque list 上仍返回 `-25208`，所以 `popupFrame` 先排除自家弹窗；`CGWindowListCopyWindowInfo(.optionOnScreenOnly)` 仍会列出其他 Space 的全屏窗口（四个应用同报 0,33 1470×923），不能按 z 序取第一个。
- **落点应用不是前台时必须显式激活**（0.108.4）：空载荷的 drop 常被接收方拒绝（提交后日志 4 次 `drop never accepted`），目标不会自己变成前台；只把 ⌘V post 给非前台 pid 不可靠。现在 `dragEnded` 取到 AX 目标后，若它不是 frontmost，先 `NSRunningApplication.activate()`，再轮询 frontmost（50ms × 10）确认，成功后才启动派发；失败则 HUD「目标应用未激活，未发送」并保留队列。实测前台 Finder + 目标 TextEdit：真实鼠标拖拽 1 次 `sent=3/3`；合成落点 8/8 激活并派发、3/3 端到端 3 条落位。
- **派发目标不能用 `source_app.pid`**：那是唤起弹窗前的应用，用户可能拖到另一个应用。`clipboard_send_paste(pid)` 本就接受任意 pid，批量路径把落点应用的 pid 显式传下去，**FFI 零改动**。

## 弹窗 UI

### macOS 13.3 兼容路径

- 13.3 是 `NSHostingView.safeAreaRegions` 的最低系统。主弹窗、设置及设置子面板保留原生安全区与窗口圆角方案。吸顶日期栏的 `destinationOut` 与 `compositingGroup()` 在两个分支共用。
- 14+ 用 `scrollPosition(id:)`、焦点容器和七个 `onKeyPress`。13 用 `ScrollViewReader`，上移沿用上一行或日期栏锚点，下移对齐选中行底部。顶部锚点滚动后再排入下一轮切换，空列表也要能切走。旧版兼容修饰器显式保存上一值，供 `newValue < oldValue` 判断方向。
- 13 的 `PopupHostingView` 在当前 key 窗口转发按键。搜索框保留空格和提交，非空文本保留左右移动。行内编辑和输入法组合态不应触发列表操作。Esc 顺序为备注、队列、大预览、主弹窗。钉图用主运行循环 common 模式的 60 Hz Timer，14+ 继续使用 display link。符号效果只在 14+ 且允许动画时启用。
- 从 Observation 迁移到 Combine 后，父视图订阅后端、队列、引导和更新徽标，列表行读取值和缩略图缓存。槽位拨盘由父视图更新绑定集合。迷你预览订阅窗口持有的 `MiniPreviewState`，图片悬停与关闭效果分别观察 `PreviewHoverState` 和 `PreviewDismissState`。队列 HUD 和批量 HUD 分别观察自身进度及提示。
- 关闭态 Perf 使用桥接头 C11 无锁字节原子与 relaxed 读写。存储放在内联函数内，避免 Swift 交叉链接出现未定义的文件级静态符号。类型检查后仍需链接两个目标并运行 G8。

- **文本悬停气泡（0.110.6）**：mini 文本直接渲染快照里的 `preview`（≤256 标量），不读 DB；点开大预览时才 `fullTextItem` 读一次全文（与 Space 同一条路径）。mini 高度用 `NSString.boundingRect` 在 12pt 下测量后 cap 到 6 行，宽度固定 320pt。大预览的 `NSTextView` 子类 `PreviewTextView` 只在 `onTap` 非空（气泡路径）时 `isSelectable=false` 并在 mouseUp 关闭；键盘 Space 打开的预览 `onTap == nil`，保持原有可选词行为，避免回归。
- **悬停角标必须放 `.overlay`，不能作为 ZStack 子视图**：角标是两枚 20pt 的固定尺寸图形，原来的 `VStack { 角标; Spacer; 角标 }.padding(8)` 最小高度 2×20+16=56pt；它一旦和内容同处一个 ZStack，就会把短文本 mini 气泡（如 `/Applications/PommeToys.app`，窗口 39pt）撑到 56pt，内容居中溢出后被窗口裁掉上下 3pt 衬边，表现为「上/下边框消失、左右仍是 3pt」的变形。改为外层 `.overlay` + 两枚角标各自 `frame(maxWidth/maxHeight: .infinity, alignment: .topLeading/.bottomTrailing)` 后，角标不再参与布局，实测四边衬边恢复均匀。
- **mini 的悬停提示不能依赖 SwiftUI `.onHover`（0.110.7）**：mini 是非激活 NSPanel，SwiftUI `.onHover` 的 tracking area 不激活，`isHoveringBubble` 恒为 false；旧版常驻左下角提示因此从未真正响应悬停。现由 `PreviewHostingView` 的 `.activeAlways` NSTrackingArea 驱动 `PreviewHoverState`（与 mini 保持展开用的是同一个回调）。图片 mini 若继续用 `ZoomableImageNSView`（NSViewRepresentable），SwiftUI 覆盖层会被 AppKit 视图盖住，所以 mini 改用纯 SwiftUI `Image`，大预览仍用缩放视图。提示为左上/右下两个 20pt 直角标记（白色线芯 + 黑色外描边，圆角端点，无文字），仅悬停时淡入。
- **大预览图片窗口必须保持图片宽高比（0.110.7 修复）**：旧 `contentSize` 分别把宽、高钳到 `maxW`/`maxH`——宽图（实测 2940×910，3.23:1）宽度先触顶 1250，高度仍按 720 算出 732，图片按宽度 fit 后上下各空 ~340pt；mini 因用统一 `scale = min(boxW/w, boxH/h)` 所以边框等宽。现改为统一 `scale = min(1, (maxW-pad)/w, (maxH-pad)/h)` 后再加 12pt padding，窗口恒等于图片比例；同一张图大预览 1250×396，四边 6pt 留白。
- **文本预览的不透明底衬与图片预览同构**：文本内容区与图片内容区使用同一套几何——`LargeTextView`（大预览）或 mini 的 `Text` 先铺不透明 `previewBackground` 底，再按内边距布局。**mini 与大预览都不再有 3pt 衬边与 11pt 内卡片**：内容直接铺满窗口，圆角、阴影全由窗口提供（`SquircleMaskView` 超椭圆遮罩 + `hasShadow`）；mini 只留文字内 9pt，大预览留 `LargeTextView` 自身 13/11 内边距 + 1px 分隔线 + `PreviewFooterBar`（底栏仍落在半透明壳上，与图片预览一致）。**图片内容的下沿要单独收圆角**：图片铺满到分隔线，若下沿平直会与底栏撞出一条硬切边；用 `PreviewBottomRoundedClip()`（`PreviewShellGeometry.bottomRoundedPath`：macOS 26+ 为 `ConcentricRectangle(上两角 .fixed(0)、下两角 .fixed(r))`，回落 `UnevenRoundedRectangle`）只收下面两个角（上沿由窗口遮罩裁，重复裁会多一层抗锯齿），半径与窗口遮罩共用 `PreviewShellGeometry.cornerRadius`（**唯一来源**；两者在下半部逐像素重合，已验证 diff = 0），展开动画里 `t` 从 0 到 1 时底栏高度从 0 长出来，图片下沿圆角正好与窗口下沿重合，不会跳变。文本预览的底色与底栏都是平铺块，不收圆角（收了反而露出壳色的凹口）。窗口尺寸里对应的 3pt 也要同步扣掉：文本 `pad 32→26`、`verticalOverhead 54→51`，图片 `padX 6→0`、`chrome 3+1+28 → 1+28`，否则内容会被遮罩裁掉 3pt。mini 高度常量 `+24` → `+18`，图片 mini 不再有 `miniPadding`（窗口尺寸 = 内容尺寸）。**为什么要去掉这圈衬边**：深色主题下 `popupBackgroundSolid`（黑 0.82）与 `previewBackground`（#1E1E1E）不同色，3pt 环 + 19pt 外壳与 11pt 内卡片的半径差会让气泡/预览看起来有一圈“边框”（亮图或纯文本上尤其明显）。文本与图片的底衬颜色、分隔线与 footer 背景保持完全一致，不必把文本栅格化成图片（保留选中、滚动与清晰度）。为保持原有文字位置与换行宽度，`textContainerInset` 从 16/14 改为 13/11。
- **mini→large 展开动画（0.110.7）**：旧实现先在气泡窗口里替换成 `.large` 的 rootView，再对活窗口做 0.24s easeOut frame 动画——首帧已是大布局，随后每帧按中间尺寸重排 `LargeTextView`/footer 或 `ZoomableImageView`，同时窗口从弹窗侧面斜穿到中心；这是「卡 + 曲线怪」的代码级根因。现在动画期间保留 mini 内容，`animateFrame` 用 `.easeInEaseOut`，`completion` 里才安装大内容并执行 `NSApp.activate`/引导上报；`updateMini` 保持 0.15s easeOut。实测（60fps `screencapture -v` 逐帧，图片与短文本各 1 次）：点击后首帧仍是 mini 内容，图片的「粘贴/关闭」与文本 footer 只在窗口到达终态后出现；文本动画帧间隔 16.7ms，图片录屏出现 1 处 33ms 间隔（不能排除录屏工具自身丢帧）。图片大预览还会把 mini 已解码的 NSImage 作为 `initialImage` 传入：未传时动画结束首帧明显模糊、约 0.2s 后才变清晰；传入后 f_050 与 f_060 清晰度一致。**补充实测（0.110.7，cua-driver 驱动真实指针与真实剪贴板路径）**：真 4K 图 3840×2160（库内原本最大只有 2940×1912；本次生成 PNG 后经 `clipboard_write` 写入剪贴板、由 monitor 实际捕获入库）hover 气泡 300×174 → 大预览 1250×709，图片区 1238×697 与 3840/2160 同比例、6pt 四边等宽、无上下空白；同一录制的窗口增长阶段（帧 78–93）15 个帧间隔中 14 个为 16.7ms、1 个为 33.3ms，窗口到终态后的内容安装处另有 1 个 50ms 间隔（在动画之外）。246,701 字符文本气泡 320×117 → 680×785，footer 显示「1,403 行 · 246,701 字符」，全文渲染无崩溃。cua-driver 截图只证明几何与内容，帧率证据仍来自并行 `screencapture -v`。
- **不能在手势的回调里同步替换 mini 的 rootView（0.110.7 修复）**：`RowHoverDetector.TrackingView.updateTrackingAreas` 发生在 AppKit display cycle 内；在其中同步调用 `PreviewWindow.updateMini` → `NSHostingView.rootView = ...` 会触发 `NSGenericException: The window has been marked as needing another Update Constraints in Window pass...`，连续扫过多行时闪退（崩溃窗口即 320×110 的 mini）。`presentHoverPreview` 对已存在的气泡改为 `DispatchQueue.main.async` 延后更新，并用 `hoverPreviewEntryId` 合并快速连续事件；只有最后一条真正替换 rootView。实测队列 3 项、文本行连续扫 6 轮、图片行连续扫 4 轮，进程存活。

- **开启（对齐 Spotlight）**：窗口 alpha 淡入 0.2s easeOut，`show()` 在 `orderFrontRegardless()` 后同步执行——刻意不放进 `DispatchQueue.main.async`（async 实测排在 SwiftUI 首帧渲染之后，启动死区 ~40-90ms）；内容初始缩放 1.04→1.0（`setContentScale`，`CASpringAnimation`，不走 SwiftUI `scaleEffect`）。**淡入看门狗**：若窗口首帧事务未提交时动画被静默丢弃，弹窗会以 alpha 0 常驻屏幕（可稳定复现）——`show()` 在 `fadeInDuration + 0.1s` 后校验 `isVisible && closeGuaranteeTimer == nil && alphaValue < 0.5`，命中则 snap 到可见；焦点延迟 `openDuration + 0.05`。
- **关闭**：普通失焦/点击外部走 `closeWithAnimation()`（popup 0.12s fade 与 preview 0.1s fade 独立并行，另有 `.common` + `.eventTracking` 双模式 Timer 0.4s 保证关闭必然执行——CA completion 在事件跟踪模式下不可靠）；拖拽后自动关闭走直接 `close()`。
- **选中高亮**：`matchedGeometryEffect(id: "itemSelectionHighlight")` 在行间滑动；hover 静态填充；删除模式（⌃⌫）高亮变红。
- **行文本 = 有界 preview 的 head……tail**：Rust `bounded_preview` 已把长文本折成 `前 180 标量……后 74 标量`（`PREVIEW_SCALARS=256`），Swift `ClipboardItem.formatDisplayPreview` 再按视觉宽度切成 `25……25`。**折叠必须遍历整段 preview**：0.100.8 为省分配加的 `collapsed.count >= 60 { break }` 会在切分之前砍掉尾部窗口，导致行尾显示的其实是头部中段（"首尾字符"退化成"首部中段"）。行内分配本身有界（preview ≤256 标量，显示行时才格式化，整库快照不预计算），所以提前退出换不来任何可测收益；空白分隔符延迟到下一个可见字符才落地（`pendingSeparator`），否则复制来的源文件几乎都以换行结尾，尾窗口会被一个 `⏎` 吃掉 2 个视觉宽度；预览面板只渲染 `item.preview` 全文，不读取列表的 displayPreview。
- **Escape 三层拦截**：SwiftUI `.onKeyPress(.escape)` → PopupHostingView NSEvent local monitor（NSTextView 第一响应者时）→ Notification 转发。优先关预览，否则关弹窗。
- FocusState 双管理：isSearchFocused（selectedIndex=0）和 isContainerFocused（selectedIndex>0），解决 TextField focus 接管后 onKeyPress 失效。**`selectedIndex` 的 `@State` 初值必须是最终值**（`items.isEmpty ? 0 : 1`）：写死 0 会让 `onAppear` 重置前先按「搜索栏选中」绘制几帧，实测呼出动画里搜索框蓝色 2pt 描边闪现一帧（243 个强调色像素），随后才消失。

- **弹窗跟随输入光标（0.113.9）**：偏好 `PopupAnchoredToCaret`（功能页，**默认关闭**）。锚点按四级降级，日志 `positionForPresentation: … caret=(…) range|marker|element mode=caret|pointer|center locateMs=N` 逐级可查：① `kAXBoundsForRange`（CFRange）——原生 App（TextEdit、系统设置搜索框）稳定可用；② `AXBoundsForTextMarkerRange`——Chrome/Safari/Electron 的网页输入框，Chromium 对 ① 返回桩值 `(0,1152,0,0)` 而不报错，所以「空矩形」必须继续降级而不是放弃；③ 焦点元素的 `AXPosition/AXSize`——Arc 这类连 text marker 都不给的（实测输入框 504×53），**只在元素高度 ≤ 240pt 时采用**，否则当整块文本区（终端、编辑器）拒绝，否则弹窗会贴到整个窗口的边角；④ 鼠标指针（零尺寸 anchor 走同一套 `originNear`，右侧翻转留 18pt 间隙）。摆位（0.115.5 起）：**下方优先，永不翻到上方**。下方空间 ≥ `minimumHeight`=180（约两条记录）就放下方，高度 = min(720, 下方空间)，水平贴锚点左沿、右侧放不下再翻转；否则放到锚点左右空间大的一侧，光标在弹窗竖直中线上，高度 = min(720, 2×(锚点 midY − visibleFrame.minY))，至少 180。左右空间不做检查：锚点近似为点，屏幕宽 ≥ 1020pt 时总有一侧放得下。实测（1470×956）：下方 290pt、右侧 217pt、左侧 217pt 均与光标不重叠。侧边模式两侧都放不下 500pt（只在 element 级锚点、输入框居中时出现）退回居中，日志 `mode=caret-center`。锚点取选区**末尾**（`location + length`），全选三行时锚点落在第三行。侧边悬浮预览按 `caretAnchorRect` 放到弹窗远离光标的一侧：实测侧边模式下弹窗在光标右侧时气泡在 x=917（弹窗右侧），旧规则会放在左侧 x=97–397、压住光标。可用区域用 `visibleFrame`：试过铺到屏幕最底部不给 Dock 腾位置，实测 Dock 画在 `.floating` 面板之上会盖住底部状态栏，已撤回；要放开必须同时 override `constrainFrameRect`，否则 AppKit 把 `setFrame` 的 y 拉回 `visibleFrame.minY`。高度是**真窗口高度**：`HistoryPopupContent` 不再写死 `.frame(height: 720)`，由 `show()` 传入，列表是 `ScrollView` 所以自动少显示几行。AX 查询在 `show()` 主线程，单次超时 25ms + 总预算 60ms，实测 6–12ms（失败路径 8–9ms），开关关闭时完全不查（`locateMs=0`）。终端类（Ghostty 只有 `AXStringForRange`/`AXLineForIndex`、无 bounds；Terminal.app 返回空矩形）拿不到光标几何，只能走指针。连带改动：连续拖拽的停放回位目标由屏幕中心改为本次呼出锚点；大预览新增按锚点居中并 clamp 进屏幕（否则贴边时溢出 365pt，已实测前后对比）；快捷槽位盘右侧放不下时翻到弹窗左侧。

### 原生列表（0.111.4 的历史实现）

滚动掉帧的根因不在吸顶头，而在 SwiftUI 行：Time Profiler 的快速滚动窗口（3.2–5.45s）里 `NSHostingView.layout` 累计 502ms、AttributeGraph 布局 442ms（v1113），行绘制本身很轻。把列表整体换成 `NSScrollView + NSTableView`（`Popup/NativeHistoryListView.swift`）后，同窗口 layout 30ms、AG 26ms、body 23ms（约 17 倍）。Animation Hitches（同一驱动脚本：开弹窗、快速上下滑动、按阶段切窗）：v1113 early 段 hitch 中位数 13/次（5 次运行共 66 次），原生版 16 次有效运行 early 段共 2 次、中位数 0；两版 late 段持平。行高固定（分隔 22 / 文本 26 / 图片 52，行距 3），无需测量；`NSTableCellView` 自绘图标、文本、缩略图、收藏/槽位/队列徽标。**`tableView.style` 必须显式设 `.plain`**：`.automatic` 在弹窗里解析成 `.inset`（`style=1`），AppKit 把每行单元格左移 6pt 并收窄 12pt，选中 pill 距弹窗边 20.5pt（旧版 5.5pt）；改成 `.plain`（`style=4`）后 `cell.frame` 与行等宽（实测 `{{0,0},{493.87,25}}`），pill 回到 11–989px。

- **吸顶日期头**：覆盖层 + `CAShapeLayer` 的 even-odd 遮罩开洞（洞高 24pt），只影响绘制与命中测试，不参与滚动内容；头部文本由 `updateHeader()` 按可见首行推算。滚动期间不重排任何 SwiftUI 视图。
- **两类 token**：`structureToken`（行集合 / 搜索 / 过滤 / 日期分组）触发整表 reload；`visualToken`（收藏、队列序号、快捷槽位、⌘ 提示）只重配可见行。两者与行数组在 `nativeListModel(from:)` 里**一次遍历同时算完**（旧实现先建 700 行数组、再各遍历一遍做哈希，且 `currentDisplayMemo` 被重复调用）。实测 p50 303µs → 135µs、p95 627µs → 253µs（perf 仪表 `swift/list.model`，各 48 次采样）。整表 reload 前记录 `ScrollAnchor`（行 id + 偏移 + 是否在顶），reload 后恢复；搜索词变化与切过滤走 `resetToken` → `scrollToTop()`。
- **点按与菜单**：mouseDown 只记 pending，mouseUp 位移 ≤3pt 才执行；队列勾选圈有独立命中矩形（`insetBy(-2,-2)`），点它只切换队列、不粘贴；右键由 `menu(for:)` 委托弹出，不再需要 SwiftUI 行 frame 快照。
- **拖拽**：`mouseDragged` 超过 3pt 启动 `NSDraggingSession`；载荷沿用旧实现（文本三种 plain UTI，富文本按目标 app 加 html/rtf，图片写临时 PNG file-url）；批量拖拽仍用空占位，内容统一由 `BatchDispenseRunner` 派发。拖拽 chip 用离屏 `NSHostingView` 渲染。
- **行内备注**：`NSTextField`（200 标量上限，自动聚焦全选，Return/Tab 提交、Esc 取消、失焦提交）包在 `NSHostingView` 里挂到行上；编辑中的行按文本行高处理。图片行同样可编辑（实测写入并回读成功）。
- **搜索高亮**：命中片段在自绘文本里加 attributed background；`#rrggbb` / `#rgb` 用 10×10 `NSTextAttachment` 色块代替文字。
- **无障碍**：行暴露 `AXCell` + `AXDescription`（同屏文本）、`AXPress`（粘贴）、`AXSelected` 与自定义动作「加入粘贴队列」。
- **滚动条只在真正滚动时出现**（0.111.6）：`autohidesScrollers = true` 本身已经做到「滚动时浮现、停下后淡出」，但**任何程序化滚动也会让它闪一次**。打开弹窗时首次 `refresh()` 命中 `resetChanged` → `scrollToTop()`，把 clip 从 0 滚到 `-contentInsets.top`（2pt），这 2pt 就足以让滚动条闪一下再消失。修法有两条：① `scrollToTop()` 先比较目标位置，已在目标就整体返回（不再调 `scrollRowToVisible`）；② 初始位置在 `scrollView.documentView = tableView` **之后**直接设好（在 `documentView` 赋值前设会被 AppKit 重置回 0）。实测（临时日志探针）：修复前打开必打 `scrollToTop from=0.0`，修复后该调用不再发生。
  - **「滚动时很晚才出现」是遮罩几何问题，不是时序**（0.111.8）：根因是日期头遮罩：`maskLayer` 挂在 `scrollView.layer` 上，洞是**整宽**的（挖掉顶部 24pt），而 `NSScroller` 是 `scrollView` 的子视图，也在遮罩范围内；knob 在轨道顶端时位于 y 8.5–34.5，有 15.5pt 落在洞里被裁掉，必须往下滚、knob 沉到 24pt 以下才完整可见。修法只有一处：**遮罩改挂到 `tableView.layer`**（滚动条不再是遮罩对象的后代），洞按 `visible.minY` 定位以跟随滚动，并在 `boundsChanged` 里补 `updateMask()`。
  - **还要压住首次呼出**：`autohidesScrollers` 在这个非 key 的 panel 里首次挂窗口时并不会隐藏滚动条（探针实测打开后 alpha 恒 1.00）。`viewDidMoveToWindow` 里 `scrollView.verticalScroller?.alphaValue = 0` 压住；**但此后必须自己负责显示**——把 alpha 归零后原生 autohide 不再把它拉回来（实测滚动时 knob 不出现），所以 `scrollWheel` 里补 `if scroller.alphaValue < 1 { scroller.alphaValue = 1 }`。淡出不用管，原生会自己做完（实测停手 1.3s 后 alpha 回落）。实测 4 轮呼出/滚动/停手：knob 竖条长度 13 / 50 / 13。
- **按键导航的锚定位置必须自己算**（0.111.11）：`scrollRowToVisible` 在两个方向上不对称——向下时它把行停在底边（每次 `+29pt`），向上时只要行「已可见」就什么都不做。于是 ↑ 导航时选中行从底部一路漂到日期头洞里才被修正一次，视觉上就是「一上一下」。修法：`scrollRowToVisible` 之后统一按 `rowRect.minY - topHoleHeight` 重设 clip origin（**不能用滚动前的 `visible.minY` 算 delta**，那会按旧锚点回推，造成每步多跳一格）。实测（屏幕截图逐帧量选中 pill 顶边）：修前向上每一步 `origin` 不变、pill 从 595 漂到 44；修后三个方向连续 12 步 pill 坐标全为 0 变化，pill 固定在 164（向上）/1306（向下）。


未实测：真实触控板双指横滑切标签（合成事件不进手势路径）；引导聚光灯 / 快捷槽位盘在原生行上的几何表现。原生列表实现在 0.111.15 被移除，弹窗回到 SwiftUI `ScrollView + LazyVStack`；`ItemRowView.swift`、`DateSeparatorView.swift` 仍在当前代码中。本节是 0.111.4 时期的历史记录。

### 弹窗开合缩放不能走 SwiftUI `scaleEffect`（0.111.4）

`scaleEffect` 会让 SwiftUI 在整个开合动画期间**按每个中间缩放比例重新栅格化整棵内容树**。列表里有自绘 `NSTableCellView` 文本时，每帧每个新比例都会在 CoreGraphics 生成一批新的字形位图（`CGGlyphBitmapCreate` / `CGGlyphBuilderLockBitmaps`），且这些位图**永久留在进程里**。实测：每次开合 +约 1500 个位图 / +1MB，20 轮 `written` 从 48M 涨到 92M 并持续上涨；老版 SwiftUI 列表同样受影响（8 轮 2.1MB），原生列表把它放大 8 倍。

修法是把缩放从 SwiftUI 移到宿主 `CALayer`：`HistoryPopupWindow.setContentScale` / `animateContentScale` 直接设 `layer.transform`。内容只按 1.0 栅格化一次，动画只缩放已渲染的位图。实测 50 轮开合 `footprint` 恒定 44.8–46.5M、`written` 56.9–57.8M 不再上涨（修复前 20 轮即 92M 且持续涨）；Animation Hitches 三次运行共 2 个 hitch，与改造前持平。

**缩放必须内嵌平移、不能设 `anchorPoint`**：`NSHostingView` 挂到窗口后约 20ms 内，AppKit 会把 `layer.anchorPoint` 与 `layer.position` 重置为 `{0,0}`（实测：设好后 `t+20ms` 已变成 `anchor={0,0} pos={0,0}`）。因此缩放中心会跑到图层左上角，视觉上表现为「从右下往左上收」，而不是 Spotlight 那种从中心收缩。正确做法是把中心锚点编进 transform 本身——`translate(cx,cy) → scale → translate(-cx,-cy)`，完全不碰 `anchorPoint`/`position`。

**缩放期间窗口会把圆角切成直角（0.111.5）**：窗口把内容裁到自己的矩形，而 1.06 倍的内容其圆角已被推到窗口边界外 ~15pt，于是窗口沿直角边切一刀。逐帧实测（60fps 录屏，取左上角每行首个亮像素的横向内缩）：开合动画中内缩从 11（圆角）掉到 0–1（直角），静止后回到 11。修法是在窗口与内容之间插一层**不参与缩放**的 `NSView` 作为 `contentView`：它铺满窗口、`masksToBounds=true` + `cornerRadius=14`，`PopupHostingView` 作为其子视图被缩放。子视图的 `frame` 必须用 `clip.bounds`（窗口坐标会把内容推到看不见），并显式设 `anchorPoint={0,0}`/`position=.zero` 让原有的中心锚点 transform 继续成立。**代价**：`contentView` 不再是 hosting 视图，所有 `makeFirstResponder(contentView)` 的调用点都改走 `HistoryPopupWindow.focusTargetView`（= hosting），否则编辑备注后焦点无法交还。

**曲线用 `CASpringAnimation` 复刻原版**：`stiffness = (2π/response)²`、`damping = 2·dampingFraction·√stiffness`、`mass = 1`，对应 SwiftUI 的 `spring(response:dampingFraction:)`；开弹窗 `response 0.2 / damping 0.85`，关闭 `1.04 倍 / response 0.15 / damping 1`，反向打开时同样回 1.0。

**`drawingGroup()` 不是替代方案**：它会把整块列表渲染成黄色错误占位图——SwiftUI 无法栅格化 `NSViewRepresentable` 承载的 AppKit 内容。

**测量注意**：`MallocStackLogging=1` 会显著改变内存行为（给每次分配附加栈记录、妨碍复用），MSL 下同一构建仍显示位图增长。判断稳态必须用无 MSL 的 `vmmap -summary`。

### 日期栏吸顶（SwiftUI 列表）

列表按天分组为 `PopupSection`，`LazyVStack(pinnedViews: [.sectionHeaders])` 让当前日期栏吸附在顶部，跨天时由下一天顶替。**头部不能用背景色遮挡**：弹窗底色本身是半透明的（浅色 0.88 / 深色 0.82 alpha），任何叠加的底色都会与周围列表形成色带，浅色主题下尤其明显（初版用两层 `popupBackground`，被判定「没有一体感」）。现改为 `destinationOut` 擦除：头部背景铺 `Rectangle().fill(.black).blendMode(.destinationOut)`，把滚到头下的行在合成组内擦掉，露出与列表完全相同的底层；`compositingGroup()`（加在滚动内容 VStack 上）是必需配套，否则会连弹窗底色一起擦穿。**两者必须成对存在**，删掉 `compositingGroup` 或换回普通背景都会退化成色带。**滚动定位不能依赖系统默认**：`scrollPosition` 是最小滚动——目标已在视口内则不动，目标在视口上方时把它顶到内容顶部，而内容顶部恒被 pinned header 压住约一行。因此方向键上移若直接以选中行为目标，选中行会缩进日期栏下（用户实测截图复现）。修法：上移时（`scrollTargetForItem(at:movingUp:)` 的 `movingUp` 分支）改以**上一行**为滚动目标——上一行被头部遮住无所谓，选中行紧随其后、必然完整落在头部下方；上一行恰是当天首行时目标换成该天的日期栏 id（日期栏顶到内容顶部即成为吸顶头，首行在其下方）。下移不变，仍以选中行为目标，最小滚动落在视口底部。实测（真机 cua-driver 方向键 + 窗口截图）：同日上移、单行上移、跨天上移（含目标行恰为上一自然日末行）的落点均为选中行完整可见；「跨天移入次日第 2 行、目标为日期栏 id 且需滚动」的分支未构造出滚动帧，仅按同一机制推导。Tab 切换沿用「先滚到顶、再切 filter」，pinned 状态在每次切换前必然解除；槽位模式 `showsHeader=false`。CPU 粗测：密集滚轮 1.5s 内本进程消耗 0.42s CPU（约单核 28%），未做 Perf 门禁 A/B。

### 触控板双指滑动切换标签页

PopupHostingView 的 `.scrollWheel` local monitor 在 ScrollView 消费事件之前拦截——只认手指手势（`event.phase != []`），鼠标滚轮/惯性动量忽略；水平位移累积 ≥50pt 且水平:垂直 ≥ 1.5:1 即在手势中途提交切换（不等松手），累积前按 `isDirectionInvertedFromDevice` 还原手指实际方向；监视器只认弹窗自身窗口的事件（`event.window === self.window`）；事件只在提交切换后才吞掉，提交前全部透传——未达阈值的横滑不产生冻结死区；`.stationary` 保留累积进度不重置（`.began` 每个手势只来一次）；`menuTracking` 期间让位。手势中途反向重定向：当前事件横向位移与已累积方向相反、且达到已累积量的 0.5 时丢弃旧 run 重新累积。

**行级过渡**：条目按 `entry_id` 保持稳定身份。剪贴板历史更新时，进出场行使用透明度与 0.96 缩放，弹簧响应为 0.28s；选中高亮滑动的弹簧响应为 0.18s。分类胶囊在 SwiftUI 中独立过渡。

### 标签顺序可调 / 可隐藏（`Popup/FilterTabStrip.swift`）

标签条从 `Button` 换成自绘手势（`DragGesture(minimumDistance: 0)`）：按下后位移 <3pt 且**松手时仍在胶囊内**才算点击（`onSelect`），水平位移 ≥3pt 且横向占优才起拖，拖动中竖直位移不误触排序；被拖胶囊的偏移在 `disablesAnimations` 事务里更新（不能跟手动画，否则追不上指针）。位置不靠 `ForEach` 重排，而是**按槽位偏移**：`HStack` 始终按已提交顺序布局，每颗胶囊用 `.offset` 挪到目标槽位，因此布局在拖动期间不变、`frames` 量出的槽位坐标始终有效（`.offset` 是渲染期变换，`GeometryReader` 读到的仍是布局几何，不会把自己拖动的位移二次计入）；插入位由「拖动中心越过相邻槽位中心的中点」判定（半槽位移即换位，且阈值只依赖固定槽位，不随邻居移动而抖动），越过时用 `withAnimation` 让邻居弹簧让位并发 `.alignment` 触感反馈。松手时把 `order` 与偏移在同一 `withAnimation` 事务里一起改：偏移归零与布局位移同步插值，两者相互抵消，邻居不会二次跳动，被拖胶囊则弹入新槽位。

**选中胶囊不能带 `matchedGeometryEffect` 拖动**：`.offset` 是渲染期变换，`matchedGeometryEffect` 用的是布局期几何，拖动选中标签时蓝底会钉在旧槽位、看着像选中了别的标签（实测视频逐帧可见）。所以 `isLifted` 时去掉该修饰符，直接画同色底（视觉上连续，松手后修饰符回来也不跳）。

顺序与隐藏集合分开持久化：`FilterTabOrder`（`FilterTabOrder` key，`[String]`）保存全量顺序，`FilterTabHiddenTabs` 保存隐藏集合。**隐藏不删顺序位**：可见序列排序后用 `FilterTabOrder.merged` 填回原顺序的可见槽位，隐藏项留在原位，重新显示即回到原处。可见数低于 2 时禁止再隐藏；`FilterTabHiddenTabs` 若解析出「全部隐藏」视为无效。每次打开弹窗回到 `全部`（被隐藏时回落到第一个可见标签，`FilterTabOrder.initialSelection` 是唯一来源，`onAppear` 也必须用它，不能再写死 `.all`）。键盘 `←/→` 与触控板横滑走 `visibleTabOrder`（跳过隐藏项），隐藏当前选中标签时回落到第一个可见标签，仍走 `switchToFilterTab` 的「先滚到顶再切 filter」。

**切换 = 先滚到顶、再切 filter**（单一主流程）：先把 `scrollTarget` 指向列表顶部锚点（`listTopAnchorID`，LazyVStack 上方恒 0 高普通视图——始终被布局，不依赖未物化行的行高估算），再在下一个 runloop turn 切换 `filterMode`。原因：滚动与内容变化同事务时，scrollPosition 与 LazyVStack 行高估算和 ScrollView 偏移保持竞速——实测滚动完全丢失或反复振荡（offset 1261→0→541→0→289），按住 ↓ 深滚后立刻切换可稳定复现。切标签后 `onChange(of: filterMode)`：关预览；`selectedIndex != 0` 时重置为新列表第一条，空列表落回搜索栏。滚动靠 `.scrollPosition(id: $scrollTarget)`，无 ScrollViewReader/`scrollTo`。

### 右键上下文菜单

`PopupHostingView.rightMouseDown` 发 `popupContextMenuNotification` → 置 `contextMenuArmed`，行 frame 按需快照（`RowFramePreferenceKey`），`resolveContextMenu` 在下一 runloop 回合 `showContextMenu`（`NSMenu.popUp` 不能在 SwiftUI 布局中途开始）。

菜单项 handler 用 `ContextMenuItemTarget`（`NSMenuItem.target` 是 weak，靠 `representedObject` 强持有）；动作一律 `currentIndex(of:)` 按稳定 entry_id 重新解析行。菜单 tracking 期间（`isMenuTracking`）Esc/←/→/⌘Z 全让位。图片行含「另存为…」（NSSavePanel 写 PNG）：保存面板是本应用的模态窗口，必然从非激活弹窗夺走 key——弹窗靠 `isPresentingModalPanel` 屏蔽这次 resign-key 的关闭（弹窗留在面板后方继续显示），`runModal()` 返回后 `makeKey()` 交还 key 状态。**不得在调起面板前 `close()`/`onClose()` 收起弹窗**（0.100.10 曾如此，实为把弹窗在保存过程中异步销毁）。

### 减弱动态效果（Reduce Motion）

系统「辅助功能 → 显示 → 减弱动态效果」开启，或设置「通用 → 关闭动画」（UserDefaults `ManualReduceMotion`，与系统值取或，走同一个 250ms TTL 缓存）开启时，所有动画统一走 `ReduceMotion`（`Utility/AppleMotion.swift`），**唯一来源**，不要在调用点各写一遍判断：

| 入口 | 语义 |
|---|---|
| `ReduceMotion.isOn` | 当前开关状态 |
| `ReduceMotion.duration(x)` | 时长 → 0（位移、形变、窗口 frame 动画） |
| `ReduceMotion.animation(a)` | 动画 → `nil`（`withAnimation` / `.animation(_:value:)`） |
| `ReduceMotion.transition(t)` | 过渡 → `.opacity`（`scale` / `move` 类位移过渡降级为纯淡入淡出） |
| `ReduceMotion.scale(x)` / `ReduceMotion.blur(x)` | 缩放 → 1、模糊 → 0 |
| `.reduceMotionSymbol(.bounce/.pulse, ...)` | 关闭 `symbolEffect`（`SymbolEffectOptions` 没有 `disable`，只能整体不施加） |

`AppleMotion.snappy/smooth/tactilePress` 自身在开关开启时返回 `nil`，所以调用点仍写 `withAnimation(AppleMotion.snappy)` 即可，不必逐个改。

**取值必须读 `CFPreferencesCopyAppValue("reduceMotion", "com.apple.universalaccess")`，不能读 `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`**：后者在进程内**缓存到进程退出**，实测用 `defaults write` 翻转偏好并 `killall -HUP cfprefsd` 后轮询 8 秒恒为旧值（同一个探针里 CFPreferences 1 秒内就变了），意味着用户在设置里切换开关后必须重启 App 才生效。

**不能只靠通知刷新**：第一版（0.113.7-dev）在 `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` 里重读偏好，实测**用户从系统设置打开开关后弹窗依旧带动画**——通知在 `defaults write` 路径下完全不发（探针监听 40s 无回调），真实系统设置路径也未能确认送达。现改为 **250ms TTL 缓存 + 每次读都校验新鲜度**（`ReduceMotionState.current()`，`NSLock` 保护）：绝大多数调用只做一次时间比较（实测 37ns + 16ns 锁），过期才真正读一次 CFPreferences（实测 314–499ns）。代价是开关切换后最多 250ms 生效，收益是**完全不依赖任何通知送达**。实测（同一份代码的独立探针）：进程以 `reduceMotion=false` 启动，外部改偏好后 t=1.5s 时 `isOn` 变 true、`duration(0.2)` 变 0、`scale(1.06)` 变 1.0。因为不再是 `@Observable`，SwiftUI 侧不做属性级重算——但所有调用点都在**动画决策点**（`withAnimation` 参数、`ctx.duration`、`body` 里的 `animation(_:)` 参数），届时读到的就是新鲜值。

**`@Environment(\.accessibilityReduceMotion)` 同样是 stale 的，不能用来替代 `ReduceMotion`**：实测（探针 app）进程以 `reduceMotion=false` 启动、外部把偏好改成 true 后，**连新建的 `NSHostingView` 视图树里该 environment 值仍然是 false**；只有「以 pref=true 启动」时才正确。也就是说它和 `NSWorkspace.accessibilityDisplayShouldReduceMotion` 同源、同样在进程内缓存到退出。`QuickSlotSettings` 原来用它，属于同类缺陷，已统一改走 `ReduceMotion`。

**`.titled` 窗口的系统出场动画要单独关**：主弹窗与设置窗是 `.titled`，AppKit 在 `orderFront` 时默认（`animationBehavior = .default`）播一段约 80ms 的缩放（用户录屏逐帧拟合：首帧 1.015，第 6 帧回到 1.0），它不经过任何 `NSAnimationContext`，`ReduceMotion` 管不到。现在两处 `orderFront` 前按 `ReduceMotion.isOn` 设 `.none` / `.default`，改后录屏首帧即与稳态逐像素一致（误差 0.13→0）。无边框面板没有这段动画，其余 HUD/引导/更新窗已固定 `.none`。

**纯透明度淡入淡出也归零**：第一版（0.113.7-dev）按 Apple「用交叉淡化替代位移」的说法保留了 alpha 动画（弹窗开合 0.2s/0.15s、侧边预览 0.14s、HUD、更新完成窗、聚光灯 scrim），结果用户打开开关后仍能明显看到弹窗淡入——这正是「呼出窗口时还是有动画」的直接来源。现全部走 `ReduceMotion.duration(_:)` 归零。`NSAnimationContext` 时长为 0 时 completion 仍会立刻回调（实测 0.0001s），所以 `lifecycleState = .open` 等状态机不受影响。

**窗口 frame 动画不能只把时长设成 0**：`NSAnimationContext` 的 0 时长仍走一遍动画事务，`PreviewWindow.animateFrame` 与 `HistoryPopupWindow+DragParking` 里都改成了「时长为 0 时直接 `setFrame` 并同步调 completion」，否则 `completion` 里的内容安装（mini→large 展开）会晚一拍。

**`CABasicAnimation` 的时长设 0 会被 CA 当成「用默认 0.25s」**，所以 `ZoomableImageView.commitTransformAnimated` 与 `SpotlightOverlayWindow.fadeScrimIn` 都是「开关开启时移除动画 + 直接落到终态」，不是改时长。

`FilterTabStrip` 的拖动排序、`QuickSlotSettings` 的槽位交换原本各自用 `@Environment(\.accessibilityReduceMotion)` 判断，现统一改走 `ReduceMotion`（拖动本身是直接操作，保留跟手；只去掉让位弹簧与触感缩放）。

**设置页里的二级弹层（`settingsPanel`）不能在关闭动画时继续用 `.sheet`**：SwiftUI 的 `.sheet` 在 macOS 上是一个 `SheetPresentationWindow`，出场走系统 ~270ms 弹簧，实测它对 `animationBehavior`、`NSWindowResizeTime` 与 `ReduceMotion` 全部无感（改窗口属性后录屏仍逐帧渐变）。现在 `SwiftApp/Settings/SheetDismissHelper.swift` 的 `settingsPanel(isPresented:content:)` 在 `ReduceMotion.isOn` 时改走 `WindowPanelPresenter`（`NSViewRepresentable` + `NSHostingController` + `NSPanel`：`.titled/.closable/.fullSizeContentView`、隐藏标题栏、`isOpaque=false`、`backgroundColor` alpha 0.001、`animationBehavior = .none`、`orderFrontRegardless()` 后 `makeKey()`），开关关闭时仍用原生 `.sheet`。**面板里必须铺 `NSVisualEffectView`（`.underWindowBackground` + `.behindWindow`）**：第一版直接把 hosting view 当 `contentView`，透明面板让深色主题的文字浮在桌面背景上、几乎看不清；设置主窗也是同样的材质栈，两者才一致。实测（100fps 录屏、裁剪到面板矩形逐帧比对）：开关开时打开与关闭各只有 1 帧变化；开关关时同一个弹层打开占约 21 帧、关闭约 70 帧，即原生动画确实恢复。无法关闭动画的只有系统自绘表面：快捷槽位的 `.popover` 与 `NSMenu`。

## 许可证体系（已归档）

> 本节记录 v0.107.10 及以前的商业版实现，相关符号（`LicenseManager`、`LicenseGateView` 等）已不在当前代码树；v0.108.0 起免费开源，G011 禁止重新引入。下文仅作历史参考。

- **激活庆祝时序**（三方协作）：激活成功且从未许可→有许可时，`LicenseManager.perform` 设置 `celebration` 并调 `licenseCelebrationDidStart()`，暂不关窗；`LicenseGateView` 观察到 celebration 后隐藏表单、窗口内播 `LicenseCelebrationView`（约 2s）；结束后 `finishCelebration()` → `AppDelegate.licenseCelebrationFinished()` 只启动 Rust 后端、不关窗——门禁回到激活确认视图，用户手动关闭（已许可时关闭不退出）。`startEntitlementTimer` 在 celebration 期间跳过维护续租。
- **在线状态轮询（仅试用/订阅）**：每 120s 向 `POST /v1/licenses/status` 或 `POST /v1/trials/status` 查询（无需签名）。后台暂停/撤销/到期在 ≤2 分钟内生效。**永久许可证不安排任何周期性检查**——签名 + 设备绑定即权威，`apply()` 时 `nextRefreshAt`/`nextStatusCheckAt` 置 nil。**关键约定**：只有服务器明确返回非活跃状态才降级；`not_found` 和网络失败一律忽略，离线 Lease 仍权威，不惩罚用户。
- **设备身份与重新激活**：设备身份 = Secure Enclave P-256 密钥对（`DeviceIdentity`），`device_id = "sha256:" + base64url(SHA256(公钥))`；物理设备另用 `hardware_anchor`（哈希后的平台 UUID）标识。误删钥匙串后同一台 Mac 重新激活时，服务器按 `license_id + hardware_anchor` 自动换绑、不消耗新座位；试用仍按 hardware_anchor 一次性计。
- **版本过旧引导**：所有许可证请求附带 `app_version`；服务端返回 `APP_VERSION_TOO_OLD` 时映射为 `EntitlementState.needsUpdate`（该错误码未收录进 `docs/licensing-protocol.md`，以代码为准）。
- **激活窗口尺寸陷阱**：`LicenseGateView` 必须固定 `.frame(width: 500, height: 470)`，否则庆祝内容替换表单时窗口被 AppKit fitting-size 压缩、错位到屏幕角落；`showLicenseGate()` 在 `makeKeyAndOrderFront` 后需再次 `setContentSize` + `center()`。
- 设置页永久许可证只显示「永久权益 · 最多 N 台设备」（刻意不展示联网验证期限）。

### 商业版本构建配置（归档说明）

历史商业版本（<= v0.107.10，封存于 `archive/commercial-v0.107` 分支）曾依赖 License Server：

```bash
# 本地开发示例
LICENSE_ENV=local COPYATTACH_LICENSE_PUBLIC_KEY='<dev 公钥>' ./build.sh

# 生产参数示例
COPYATTACH_LICENSE_SERVER_URL='https://license.example.com' \
COPYATTACH_LICENSE_KEY_ID='production-key-id' \
COPYATTACH_LICENSE_PUBLIC_KEY='<production Ed25519 public key>' \
./build.sh
```

参数原写入 App bundle 的 `Info.plist`（`CopyAttachLicenseServerURL/KeyID/PublicKey`）；自 v0.108.0 起软件完全免费开源，客户端已不再需要此类配置。历史协议细节见 `docs/licensing-protocol.md`。

## 签名与分发

### 钥匙串弹窗

钥匙串条目（Lease + 设备密钥，svce=`com.example.copyattach.licensing`）按创建应用的代码签名授权。**必须用正式签名身份构建**：ad-hoc 签名的 cdhash 每次构建都变，导致每次重开 App 都弹钥匙串授权（可能弹两次）。用正式身份后首次启动点一次「始终允许」即永久免弹。`build.sh` 自动用 `security find-identity -v -p codesigning` 并按 `Developer ID Application|Apple Development` 过滤取第一个匹配身份（与 CI 同一套规则），找不到可用身份时仅可新建或替换 ad-hoc 产物，已有正式签名包会保留。

### GitHub Actions 分发

`rustup target add aarch64-apple-darwin x86_64-apple-darwin` 后，在同一台 Apple 芯片 Mac 上分别用 `ARCH=arm64 ./build.sh` 和 `ARCH=x86_64 ./build.sh`，每次构建后立即执行 `build/package_dmg.sh`。Cargo 产物在 `target/<triple>/release/`，`Publish.swift` 在宿主运行。版本、架构、最低系统分别从 Cargo、Mach-O、构建常量取得。CI 按架构隔离缓存和 artifact，汇总两份公证 DMG 后一次上传，蓝奏云逐份压缩。Rosetta 下按运行二进制的编译架构选择 Intel 包。

CI（`.github/workflows/build.yml`）已修复的关键坑：

1. **环境级 secrets 对 job 不可见**：签名步骤所在 `build` job 必须声明 `environment: src2release-env` 才能读到 `MACOS_CERTIFICATE` 等 secrets，否则静默跳过、产物为 ad-hoc。
2. **步骤级 `if: env.MACOS_CERTIFICATE != ''` 永远为 false**：`if` 条件看不到步骤自己的 `env:` 映射。改为步骤始终运行 + 脚本内 `[ -z ]` 守卫。
3. **证书配了却找不到身份时显式失败**（`exit 1`）：避免静默发布 ad-hoc 产物。
4. **公证流程**：先 `build/package_dmg.sh` 打包，再 `notarytool submit` + `stapler staple` 作用于最终 DMG（需 Developer ID + `MACOS_NOTARIZATION_ACCOUNT/PWD/APPLE_TEAM_ID` secrets）。仓库当前的 `MACOS_CERTIFICATE` secret 是 **Apple Development** 证书：发布 CI 优先用 Developer ID Application，没有时用 Apple Development 签名；非 Developer ID 身份自动跳过公证，不能因「发布需要 Developer ID」报错（0.115.2 曾因此卡在签名步骤）。
5. **发布仓库即源码仓库**（2026-10 起 `wonaren/copy-attach` 已公开）：`release` job 用 `github.token` + `contents: write` 直接发布，不再向 `copyattach-release` 镜像、不再需要 `PUBLIC_RELEASE_TOKEN`，`sync-readme.yml` 已删除。应用内 GitHub 下载路径必须与新仓库一致：`releases/download/v<version>/CopyAttach-<version>-macos-<arch>.dmg`。删除旧镜像仓库后，旧版本 App（蓝奏云主通道 + 旧 GitHub 兜底）的 GitHub 兜底会失效，但蓝奏云主通道仍可用，升级到新版本即恢复；新版本起改为 GitHub 主通道、蓝奏云兜底。

验证：`codesign -dv --verbose=4 CopyAttach.app | grep Authority` 必须是身份证书而非 `Signature=adhoc`；`codesign --verify --deep --strict` 通过。

## 其他前端细节

- Swift 解码一律离主线程（0.99.16）：列表行缩略图经 `ClipboardBackend.loadThumbnail`（Task.detached 内 FFI 读 + PNG 解码 → 8MB NSCache，countLimit 120），行 body 只做同步 NSCache 命中检查；预览大图经 `ImageDecode.previewImage`（预算 = min(源最长边, max(显示尺寸×scale, 2048px))，2048px 是下限 floor 而非上限）。
- `AppIcon+Ext.swift`：bundleId → 36pt 单尺寸图标缓存（NSWorkspace 图标多尺寸全量可达数百 KB/张，18pt 行只用 36px，缓存前降采样）。
- 日期分组：`DayGroup` 按日历日分组，`PopupRow` 在扁平列表中渲染分隔符+条目行。**底栏计数使用原生 `.contentTransition(.numericText())`（不加 `.drawingGroup()`）+ 启动时 `FontCacheGuard.applyCap()` 压限 `CGFontCache` 至 `64 KB`**（详见下条逆向根因与真机实测）：早期未压限时每次值变化都会在 `CGGlyphBuilderLockBitmaps` 滞留约 1.2–1.4MB（20 次切 Tab 堆增长 +28.9MB），曾临时用 `.drawingGroup()` 切 Metal 止漏，又引入开窗与每次计数变化 +40MB 瞬时峰值；后经逆向定位到根因并由 `FontCacheGuard` 根治，不再需要 `.drawingGroup()` 或自制滚轮。日期分隔符与队列 HUD 的 `numericText` 同样自动受 `FontCacheGuard` 保护，无需 `.drawingGroup()`。
- swiftc 必须 `-O -whole-module-optimization`——缺省 `-Onone` 会让 SwiftUI 前端全速跑在未优化代码上（build.sh 已处理）。
- **声音与队列 tap 不占主线程**：`ClipSound.play` 入专用串行队列（AVAudioEngine 冷启动 38–42ms 不再拖住弹窗关闭动画）；`QueueEventTap` 迁到专用 `.userInteractive` 线程的 run loop 并持 activity assertion（同 QuickSlotEventTap；`tapDisabledByUserInput` 等安全输入结束再启用）；`CaretAnchor` 对取回的 focused AX 元素也设置 25ms `AXUIElementSetMessagingTimeout`（只设 app 元素时子元素查询默认可等 1.5s）。

- **底栏 `numericText` 滞留根因（逆向确认）与 `FontCacheGuard` 根治（2026-12-28，0.116.1-dev）**：Hook `RenderBox`（`RBDisplayListInterpolator` / `RBAnimation`）与反汇编 `CoreGraphics`（`CGGlyphBuilderLockBitmaps` / `CGFontCacheCreate`）确认：`.numericText()` 内部由 2 组弹簧（Spring 0: `m=1, k=344, c=37, dur=0.50` 驱动 `alpha`/`relative-blur(0, 0.25)`/`scale-center(0.39844)`；Spring 1: `m=2, k=470, c=34, dur=0.80` 驱动 `relative-translation(0, 0.59375)`）+ `sequence-left(begin=0.1490, dur=0.80)` 组成。不加 `drawingGroup` 时 `CGDrawingLayer` 走 CoreGraphics CPU 路径，每帧新浮点 `scale` CTM 在 `CGFontStrikeKeyInit` 全部 cache miss（单次 `299→300` 生成 140 条 `CGFontStrike`）；CoreGraphics 存在 ~20× 记账偏差——每条 strike 在 `Malloc Small` 分配 `0x870`（2160 B）+ 2048 B ≈ 4.2 KB，但 `CGFontCache` 只记 ~200 B 位图字节，默认 `maxSize = 16,000,000 B`（15.26 MB）下会堆积至 ~300 MB 才淘汰（这就是隔离 `NSHostingView` 仍泄漏的根因，因 `CGFontCacheGetLocalCache()` 为进程全局）。启动时 `FontCacheGuard.applyCap()` 通过 `dlsym` 调用 `CGFontCacheSetMaxSize(cache, 64 * 1024)` 后：离屏 100 次变化 `fp` 稳在 15.69 MB（默认增长至 35.70 MB）；300 行中英文 `CTLineDraw` 仅占 21.8 KB 缓存，1500 行耗时 18.1 ms（0.30 ms/25 行）无性能退化。
- **底栏动效真机 A/B（2026-12-28，0.116.1-dev，cua_agent 隔离实例 + 300 条库，各 2 轮一致）**：
  - `numericText + drawingGroup`：开窗峰值 82.9/83.2M（稳态 44.4/44.8M），+1 变化冲到 85M，+20 变化后稳态 52/54M、峰值 93M，关闭后 48.5M。
  - 裸 `numericText`（无 cap）：开窗峰值 41M，+20 变化滞留 40.4→64.4M（Malloc Small 27→50MB），关闭才回 40.7M。
  - `RollingCountLabel`（已删）：开窗峰值 41M（稳态 40.6/41.2M），+20 变化后稳态 47.5/47.9M、峰值 49.5M，关闭后 44.4M，但方向/曲线/模糊与原生差异大。
  - **当前方案：原生 `numericText`（无 `drawingGroup`）+ `FontCacheGuard(64KB)`**：启动 16.9/17.0M，开窗全程 **40.5/40.6M 无尖峰**（+0.5s/+2.0s 一致），+1 变化峰值 47.9/48.0M 回落 41.1/40.7M，连续 +20 次捕获（300→321 条）全程内核峰值 **48.5/49.9M**、静置稳态 **43.1/44.0M**（比 `RollingCountLabel` 还低 ~4MB），关闭后 **39.7/40.8M**，且 100% 保留原生逐位动画。
- **占位符脉冲不用 `symbolEffect(.pulse)`**：探针实测同屏 5 个及以上 pulsing SF Symbol 一次性多占约 40MB（20 个 60MB vs 静态 15MB，1–3 个不触发）；`ShimmerPlaceholderCard` 改为 `Image` opacity 呼吸（0.45↔1.0，0.9s repeatForever，ReduceMotion 时不动画），20 个仅 15.2MB，视觉相同；shimmer 保留。大预览里单个占位符的 pulse 保留（低于阈值）。
- **缩略图预热 `prewarmThumbnails`**：每次 `reloadItems` / `publish` 发布后，在后台按顺序解码最多 16 张尚未缓存的图片缩略图写入现有 `thumbnailCache`（`prewarmGeneration` 取消旧任务，写入前复查缓存避免覆盖）。启动后、首次开弹窗之前即可完成，常规开窗首屏与图片标签页不再闪占位；缓存仍受 120 项/8MB 上限约束。

## init 失败分级（0.105.4-dev）

**问题**：`open_db()` 返回 `Option<Connection>`，把「文件只读 / 权限拒绝 / 磁盘满 / 路径打不开」与「busy / locked 瞬态」
一律压成 `None` → `clipboard_init_with_threshold_and_favorites` 统一返回 0 → Swift 无限 5s 重试，用户看不到任何原因。
P0 崩溃（FFI 未初始化 panic）正发生在这个「重试中但弹窗可开」的状态里。

**修复**：`src/db/schema.rs` 新增 `DbFailure { Transient, PermanentEnvironment, Corrupt }` 与
`classify_db_error(&rusqlite::Error)`，按 SQLite 错误码分类：

| 错误码 | 分类 | 语义 |
|---|---|---|
| `DatabaseCorrupt` / `NotADatabase` | Corrupt | 文件不可用，只有替换能修 |
| `ReadOnly` / `CannotOpen` / `PermissionDenied` / `DiskFull` | PermanentEnvironment | 文件是好的，环境不行；重试无用 |
| `DatabaseBusy` / `DatabaseLocked` / `SystemIoFailure` / 其他 | Transient | 重试可能成功 |

`clipboard_init_with_threshold_and_favorites` 返回码（与 Swift `StartResult` 一一对应）：`1` started ／ `0` retryable（冷却重试）／
`-1` corrupt（备份重建对话框）／ **`-2` permanentEnvironment**（新，弹「无法读写 + 重试/退出」，**不提供重建** ——
数据库完好，重建会毁掉好数据去掩盖一个可修的环境问题）。

**实测**（对产物 dylib 直接调用，隔离 `HOME`，仅用 Rust 二进制以避免钥匙串）：

| 场景 | 返回 |
|---|---|
| 干净目录（新建） | `1` |
| 垃圾文件冒充 DB | `-1` |
| 有效 DB 置为只读（0444） | `-2` |

**回归测试**：`src/tests/db.rs::db_failure_classification` 用**真实** SQLite 错误（真写只读文件、真读非 DB 文件）断言分类，而非手工构造错误值。

**注意**：`presentDatabaseUnusableDialog` 的「重试」分支最初同步调用 `startBackendIfNeeded()`，此时
`databaseUnusableDialogShowing` 尚未被 `defer` 清除 → 若环境仍未修好，嵌套对话框被守卫静默吞掉，
用户点「重试」后没有任何反馈。改为 `DispatchQueue.main.async` 让本次调用先展开。


## 启动重试：二进制指数退避（0.105.5-dev）

**背景**：旧实现是固定 5s 冷却，且 `permanentEnvironment`（只读/权限/磁盘满）会停止重试循环——
用户即使修好了环境也不会自动恢复，必须重开应用。

**机制**（`AppDelegate`）：

- `delay_n = min(60s, 2s × 2^(n-1)) × jitter(0.75–1.25)`，`n` = 连续失败次数。
- 失败递增 `startFailures`；**成功时清零**（并记录「backoff reset」日志，供分析器/支持使用）。
- `scheduleMaintenanceTick` 用 `currentStartRetryDelay()` 计算下一次重试时刻（**不是**硬编码 5s——
  否则会静默抵消退避）。
- `permanentEnvironment` **不再停止重试**：环境类故障正是「用户在带外修好、应用需自愈」的场景。
  对话框改为用户主动触发（按热键时）的说明面板，且其「重试」按钮会清零退避以立即重试。
- 抖动用于打散与许可维护、剪贴板轮询等周期工作的相位，避免重试总是与无关工作同一瞬间触发。

**实测（真实 GUI + 真实启动路径，隔离数据目录；`COPYATTACH_DATA_DIR` 覆盖，HOME 保持真实以保留钥匙串）**：

```text
Rust backend refused to start: database unusable in this environment (attempt 1); ... next in 1.7s
Rust backend refused to start: database unusable in this environment (attempt 2); ... next in 4.2s
Rust backend refused to start: database unusable in this environment (attempt 3); ... next in 7.9s
# 用户修好写权限（chmod 644），无任何 UI 交互：
Rust backend started after 3 failed attempt(s); backoff reset
db.write after recovery: 1        <- 恢复后捕获写入正常
```

- 退避实测：1.7s → 4.2s → 7.9s（2s×2^k × jitter，符合预期）。
- **自愈实测**：恢复写权限后 **6s 内**自动重新启动后端并恢复采集，无需重开应用或点击任何按钮。
- 真实库 `REAL_DB_BEFORE == REAL_DB_AFTER`（size/mtime/perms 均未变），测试全程未触碰用户数据。

**测试钩子**：`COPYATTACH_DATA_DIR`（仅测试用，正常未设置时无任何影响）——
因为对真实库做 `chmod`/符号链接会被文件沙箱拒绝（`Operation not permitted`），
无法在不破坏用户数据的前提下注入只读故障；该钩子让真实启动路径可被完整验证。

## 鲁棒性审查（2026-09-16，第一性 + 实测）

审查方法：代码取证 + 真实路径复现。凡未实测者标注为「假设」。

### P0：FFI 无初始化时 panic 直接 abort 进程（已修复，已实测）

- **代码事实**：`backend()` 在 `OnceLock` 未初始化时 `expect` panic；它被 ~30 个 `extern "C"` 入口调用。
  Rust panic 跨 `extern "C"` 无法 unwind，运行时报 `panic in a function that cannot unwind` → **abort（SIGABRT）**。
- **可达性（代码 + 运行证据）**：`clipboard_init_with_threshold_and_favorites` 受 entitlement 门控，失败返回 0 时 Swift 进入 `retryable`
  重试循环，而 `togglePopup()` 只在 `databaseCorrupt` 时拦截——`retryable` 状态下弹窗仍可打开，
  `setPopupVisible(true) → refresh() → clipboard_get_count()` 即命中 panic。实测日志中确有 
  `failed to create table: attempt to write a readonly database` → `will retry` → 之后仍收到 `HistoryPopupWindow.show()`。
- **实测复现**：对一个**未调用 `clipboard_init_with_threshold_and_favorites`** 的进程直接调用 FFI（C 程序链接产物 dylib）：
  `clipboard_get_count` / `clipboard_get_item_type` / `clipboard_get_image_thumb_by_db_id` 均 `EXIT=134`（SIGABRT）。
- **修复**：删除 panicking `backend()`（编译期强制所有调用点处理未初始化），全部改为 `try_backend()` + 文档化哨兵值。
  **实测**：同一 C harness 修复后 `EXIT=0`，分别返回 `0` / `-1` / `NULL`。
- **回归防线**：`test_recoverable_backend_accessor_is_the_only_accessor`；真正的端到端证明是 C harness（见上）。

### P1：拖拽图片的 fatalError（已修复）

- **代码事实**：`ClipboardDragProvider` 图片分支在 `item.imageData == nil`（仍在编码、行被裁剪、DB 读取失败）时 `fatalError`；
  写临时文件失败同样 `fatalError`。文本分支则是 log + 空拖拽——**同一策略两种实现，不一致**。
- **触发场景**：图片 Phase 2 尚未落库时（`dbId=0` 但列表已显示占位行）用户直接拖拽，或磁盘/权限异常。
- **修复**：图片分支改为与文本一致——`debugLog`/`errorLog` + 返回空 `NSItemProvider`，拒绝拖拽而非崩溃进程。

### P1：`pasteboard_change_count()` 的 `.expect()`（已修复）

- **代码事实**：`pasteboard_change_count()` 返回 `Option<i64>`（pasteboard 不可用时为 `None`），调用点却 `.expect()`。
- **修复**：改为显式失败——返回 0 中止粘贴。注释说明代价：此时已写入剪贴板但**不发 ⌘V**，
  用户不会粘贴到内容，也避免了「无法识别自写入」导致监控把自身粘贴重新捕获为一条新记录。

### P2：整条单阶段粘贴路径是死代码 + 有一致性缺陷（已删除）

- **代码事实**：`select_and_paste_impl` 在写完剪贴板后 `thread::sleep(50ms)`，仅有的三个调用者
  （`clipboard_select_and_paste{,_by_id,_as_path_by_id}`）在 Swift 侧**无任何调用者**；
  `ClipboardBackend.selectAndPaste(at:)` 也无调用者（弹窗走两阶段 API）。
- **为何危险**：该实现正是仓库文档记录的「⌘V 可能在弹窗仍为 key 时发出」缺陷形态（实测 7/7，微信丢短文本），
  且阻塞调用线程。保留它等于留一个随时会被误用的陷阱。
- **修复**：删除该函数与三个导出、Swift 包装、桥接头声明；更新引用它的测试为两阶段 API 的等价断言。

### 已核查但判定为「非问题」（附证据，避免重复排查）

- **`DayGroup.preconditionFailure` / `separatorID` 溢出**：Calendar 对任意 `UInt64` 时间戳都返回非 nil 组件，
  key 恒为正（实测 0 / 1 / 负值 / 1970 / 2100 / 1e15 均安全）。不可达。
- **`LargeTextView` 的 `textContainer!`**：`NSTextView` 构造后 textContainer 必非 nil，不可达。
- **`imageops`、madvise、claim 契约**：既有的 `docs/engineering-notes.md` 已覆盖，未发现新问题。
- **`stress-test` 下 2 个 `memory_probe` 失败**：是沙箱禁止 `ps`（`Operation not permitted`），
  与本仓库代码无关；CI 跑的是默认 feature 的 `cargo test`（117 passed）。

### 仍存在、本次未改（列为待办，需产品决策或独立验证）

1. **`lock().unwrap()` × 60**：任一持锁线程 panic 会污染 mutex，其余线程随后全部 panic。
   当前已达成的安全边界是「FFI 入口不再因未初始化 panic」，但 DB/monitor 内部的 panic 仍会级联。
   按仓库「不搞兜底」原则，不建议统一吞掉 poison；更合适的是消除可 panic 的持锁区（见第 2 点）。
2. ~~**`open_db()` 吞掉具体错误**~~ —— **已修复（0.105.4-dev）**，见上文「init 失败分级」。
   旧行为：只读/权限/磁盘满与瞬态失败无法区分 → init 统一返回 0 → 无限 5s 重试
   （该状态下弹窗仍可打开，正是上面 P0 崩溃的温床）。
3. **`monitor.rs` 的 `unreachable!`（text capture 得到非 text 条目）**：属不变量断言，当前调用链不可达，暂留。


## 事件驱动刷新（0.105.6-dev，capture → UI 实测 p95 522ms → 0.46ms）

- **问题**：`ClipboardBackend` 在弹窗打开期间用 0.5s Timer 轮询三个计数器；实测一次捕获
  从落到 DB（`db.write` p95 0.9ms）到 UI 察觉 p50 135ms / p95 522ms——延迟全部来自轮询周期。
- **机制**：Rust `HISTORY_EVENT`（`Mutex<u64>` + `Condvar`）+ FFI `clipboard_wait_for_history_change`；
  Swift 在后台 Task 阻塞等待，唤醒后回主线程刷新。超时 3s 仅作丢通知兜底，正常路径不触发。
- **释放语义**：`mark_history_changed()` **必须在持有 history 锁时**调用（先递增 `HISTORY_REVISION`，
  再在同一临界区写 pending + `notify_all`）——这是「不会漏唤醒」和「多次变化合并为一次重载」的共同前提。
  现有通知点：捕获（文本/图片 Phase1）、图片 Phase2 db_id 回填、粘贴 move-to-top、删除、撤销、清空、
  百分比裁剪、`reload_history_from_db`、迁移内存镜像。
- **踩坑：非原子追加会互相覆盖**。Rust `perf::emit` 曾分两次 `write_all`、`backend::write_log_line` 曾分四次写、
  Swift 曾用 `FileHandle.seekToEnd()+write`。并发下实测丢过一条 `capture.text` 记录，并出现
  `...data=text__CA_PERF__ v=1 ...` 粘连行。三处现均为「整行拼好 → 单次 write → O_APPEND」；
  分析器 G5 门禁拒绝 torn 行而非误解析。
- **踩坑：时钟字段语义**。`t`(单调) 与 `wall`(墙钟) 必须同一瞬间取值；曾在 span 结束时取 `wall`、
  开始时取 `t`，长 span 上二者相差一个 span 时长，被 G4 门禁捕获（R² 0.9899、~3000ms 残差台阶）。
- **可观测性**：`reload.wait`（等待时长）+ `reload.event_wake`（事件唤醒标记）+ `list.published`；
  链 `capture->ui_observed`（后端→UI 察觉）与 `capture->list_published`（含重建+发布）。

### 发布契约审计：按「是否真的会被看见」定级（0.105.6-dev）

事件驱动刷新的本质是一条唯一通路：waiter 不轮询脏标记，只阻塞在 condvar 上，被唤醒后重载。
因此「内存变更 → UI 可见」几乎完全依赖 `mark_history_changed()`。据此逐个核对全部变更点后，
共发现 5 处「变更未发布」。但**是否构成真实缺陷，取决于该变更有没有消费者、消费者当时是否活着**——
第一版审计把 5 处并列、暗示同级危害，是过度声称。按可观察后果重排如下：

**1. 真实缺陷（已修，根因在 Swift 侧）——`clipboard_set_cleanup_threshold`（`ffi/accessors.rs`）**
裁剪在锁内 `hist.pop()` 后从不发布。消费方是设置页「存储统计」：`InlineSettingsView+StorageTab.swift`
直接渲染 `backend.items.count`（`textCount`/`imageCount` 也来自 `backend.items`）。关键事实：
**弹窗（唯一持有 waiter 的地方）在设置窗打开时必然是关闭的，所以那一刻根本没有 waiter 在等**
——即使 Rust 发布了也无人接收。真正治病的是 Swift 侧：`ClipboardBackend.setCleanupThreshold`
此前只调用 FFI、不刷新，现补一次 `refresh()`（它按 count 变化门控，所以提高阈值仍是 no-op）。
Rust 侧的发布照旧保留：让该变更在有 waiter 时（例如将来设置页与弹窗并存）也正确，且与契约一致。

**2. 结构性隐患（已修，当前近乎不可达）——`monitor.rs` 三处回滚**（Phase2 编码失败 `hist.retain`、
文本写库 `Err`、DB 锁 poisoned）：都先经头插并发布给 UI，失败后又把该条从内存移除，却不再发布。
后果是 UI 可能短暂显示一个从未落库、随即消失的条目（点它会静默粘贴失败）。但回滚发生在同一后台
串行流程的毫秒窗口内，且 3s lifeline 会自愈；现实中要撞上需要极精确的时序。修（成本为零）但不夸大。

**3. 无收益、已回退——`clipboard_set_custom_label` 的发布点置于锁外**。这是一处**顺序**违规
（契约要求持锁发布），但 `ClipboardBackend.setCustomLabel` 已在 Swift 侧同步更新 `items[idx]`，
UI 走本地状态即正确；label 又是覆盖式幂等写，懒重载的旧值快照无损。没有可观察收益，故回退，
不在测试中断言它。

**验证**：`test_history_mutations_publish_a_revision`（`src/tests/backend.rs`）断言「裁剪使
`HISTORY_REVISION` 前进」与「no-op 阈值变更不得发布」。反向对照：删掉 `if hist.len() != before`
守卫，测试如期以 `(1 -> 1)` 失败，恢复后通过——证明测试确在检测该缺陷。
`cargo test` 120 passed（原 119），`clippy --all-targets -D warnings` 干净。

**教训（写给自己）**：这一轮先把 5 处并列、用「变更必发布」的契约去证明「用户可见」，
是把**机制正确性**当成了**用户可见性**，又一次踩到「推导≠验证」。正确的判据是：该变更有没有
消费者、消费者在那一刻是否活着。缺了这一步，「已修复/有危害」都只是假设。

**同时消除的测试隐患**：`src/tests/backend.rs` 的 4 个用例共享进程级 Backend 的同一 `Vec`，
却并行运行；新增的裁剪用例会与 `test_clipboard_delete_by_id_returns_zero_on_failure`（断言小 id 不存在）
等相互踩踏。已加 `SHARED_STATE_LOCK` 串行化，连跑 8 次稳定全绿。

## 内存与释放语义审计（0.105.7-dev，含真实 GUI 路径验证）

起点是一个纯静态问题：「频繁随机操作后，内存管理有没有不合理的地方」。结论是**账本健康、契约不一致**：
活进程 13 小时后 `Writable written=75.9MB`、`resident=40.9MB`、`Malloc Large (Reusable) 25.1MB 且 resident=0K`
——madvise 契约在真实路径上确实生效；问题集中在「同一份契约在不同调用点被不同对待」。
共修 7 项，按危害排序，全部带实测或编译期证据。

### ① `clipboard_trim_oldest_percent` 吞掉 DB 失败后照旧删内存（真 bug）

原实现两处错，第二处比第一处更深：

1. DB `DELETE` 失败只记日志，随后**无条件**从内存移除，且返回 >0 → 调用方（设置页百分比裁剪）判定「成功删了 N 条」。
   后果：DB 行还在、内存条目没了，重启后这批「已删除」条目**全部复活**。这是全仓唯一违反「DB 失败则不动内存」契约的路径
   （`delete_by_id` / `clear_history` / `select_and_paste` 都是 DB 优先）。
2. 内存移除用的是**尾部位置**（`split_off`），而 DB 删除按 `rowid` 顺序——两者不是同一个集合。只要列表顺序与 rowid 顺序出现分歧
   （异步捕获 / Phase 2 回填 / 撤销），删掉的内存条目就可能与 DB 删掉的行**对不上**。这与 `db_id 不变量` 是同一类错误。

修法：先 `SELECT id ... ORDER BY id ASC LIMIT n` 取确切 id 集 → 按该集合删 DB → **仅当 DELETE 成功**，按 `db_id` 从内存 `retain` 掉同一集合。
返回「DB 实际删除的行数」，而不是请求数。`trim_db_history` 改为返回 `Result<(), ()>`——clippy 随即抓出 3 处未处理的调用点，
说明返回类型本身就是比注释更强的约束（`persist_entry_to_db` 里它现在参与事务，失败即整体回滚）。

**验证**：`test_trim_oldest_percent_leaves_memory_intact_when_db_delete_fails`，用真实 `PRAGMA query_only` 制造写失败（非 mock）。
反向对照：还原旧语义后该用例以 `left: 4, right: 0` 失败，恢复后通过——证明用例确在检测该缺陷。

### ② `entry_id` 会被复用 → 收藏错乱（正确性，非内存）

`favoriteIds` 无裁剪只是表象。实测确认了真正的机制：`entry_id` **可以重复发放**。
`NEXT_ENTRY_ID` 唯一的初始化点是 `clipboard_init_with_threshold_and_favorites` 的 `prime_entry_id(max_loaded + 1)`，而 `max_loaded` 只来自**本次加载到的行**；
清空历史后重启 → 表为空 → `max_loaded = 0` → 新 id 从 1 重新走 → 穿过 `favoriteIds` 里记录的 1228/1286/1477/1483/2141，
于是**无关的新内容被标成收藏**（实测该 5 个 id 与 `COUNT(*)=1093`、`MIN=304`、`MAX=2395` 的库状态相符）。schema 里 `entry_id` 无 UNIQUE 约束，DB 层不报错。

修法（两层，缺一不可）：

- **持久化高水位**：新增 `clipboard_meta(key,value)` 存 `entry_id_watermark`；`insert_entry_to_db` 成功即 `MAX(value, entry_id)` 抬升
  （放在插入点而非退出时：崩溃或「收藏后立刻清空再退出」都不能丢记录）；init 取 `max(max_loaded, watermark) + 1`，
  并把 `prime_entry_id` 从 `store` 改成 `fetch_max`（单调不回退）。
- **Swift 侧收敛点**：`pruneFavorites(against:)` 挂在**唯一的列表发布点**（`reloadItems` 的 main-async 段），
  一次覆盖删除/撤销/两种裁剪/清空，且幂等、无变化时不写 UserDefaults。

**验证**：`test_entry_id_never_reused_after_clear_and_restart`。反向对照：去掉插入时的抬升，用例以 `left: 0, right: 5` 失败；恢复后通过。

### ③ `claim_pages` 的返回值在 29 处被忽略（编译期强制，非运行时验证）

契约文档写明「返回 false 时调用方必须视该缓冲为不可用」，但只有池路径遵守；池外 29 处读取侧调用点全部忽略返回值。
加 `#[must_use]` 后编译器一次性列全 29 处（`cargo clippy --all-targets -- -D warnings`），逐点表态。

统一规则：**认领被拒 = 该操作显式失败**（`vec_to_raw`/`to_ffi_cstring`/快照 rows/搜索 id 返回 null，预览解码返回 null，
paste/undo/文本读取返回失败，迁移行跳过并在下次启动重试），并在错误路径补上释放侧对称（认领过就 `mark_pages_reusable` 后释放）。
这一条是**编译期强制**，不是运行时验证：日志里 `madvise ... failed` 实测 0 次，这些分支从未被触发过。

### ④ 死代码：9 个零调用 accessor 与一段不可达分支

`clipboard_get_item_{type,timestamp,source_name,source_bundle_id,label,text}`、`clipboard_get_image_{thumb,full}`（index 版）、
`clipboard_get_image_size` 在 Swift + Rust + header 之外**零引用**（`_by_db_id` 是不同函数，仍在用），合计 218 行 = `accessors.rs` 的 36%
（601 → 412 行，另有 9 条头文件声明）。同时删掉 `HistoryPopupWindow.show()` 里恒不可达的复用分支——`close()` 无条件把 `popupHostingView` 置 nil，
自 0.101.0 起该分支永不成立。`clipboard_get_image_full` 的注释写「先查内存缓存」，实现里**没有任何缓存检查**，一并改正。

**踩坑**：第一次删除用「逐函数找边界」的脚本，因相邻函数 doc 注释重叠而切坏了文件（`unexpected closing delimiter`）。
已从 git 还原，改用「函数头 → 第一个列 0 的 `}`」大括号配对重做。删除类脚本必须校验骨架，不能只信行号推算。

产物验证：`nm -gU` 确认新符号 `clipboard_purge_stale_drag_images` 存在、上述 9 个 accessor 已从二进制消失。

### ⑤ 三个临时目录三套清理策略，其中一套的触发条件可能永不发生

`Undo/`（启动清 + 逐次删）与 `Paste/`（60s TTL + 启动清）都有界，`Drag/` 只在**下一次图片拖拽开始时删光整个目录**。
实测后果：一个 2026-09-16 23:31 写入的 207,388 B PNG，到 09-17 23:11 仍在磁盘上，跨了多次进程重启。

修法：抽出 `purge_age_out(dir, ttl)`，`Paste`/`Drag` 共用；Drag 加 60s TTL（与 Paste 同源：拖放目标可能在手势结束后仍在读文件），
Swift 侧从「删光目录」改为「写完新文件后扫过期」；启动时两个目录各清一次。新增 FFI `clipboard_purge_stale_drag_images`。

**验证（真实 `$TMPDIR`，判别性）**：放入 2 小时前的 `stale-probe.png` 与刚写的 `fresh-probe.png`，重启后 `stale present: NO` / `fresh present: YES`。
那条 09-16 的 207KB 残留也在真实路径上消失了。反向对照：把判据改成「凡到访即删」后，单测 `test_temp_purge_removes_only_aged_out_files` 如期失败。

### ⑥ 预览解码没有并发上限（缩略图有 4 槽）

`thumbnailDecodeSlots = DispatchSemaphore(value: 4)` 只约束了列表行；预览解码经由 `Task.detached` 无闸门，
而它是更重的一条：交付缓冲最大 `maxPixel²×4`（实测 2293×1440 源 → 13,207,680 B），且活到预览关闭。
Rust 侧的「单槽」`IMAGE_DECODE_SCRATCH` 是**复用机会**而非并发上限（第二个调用者 `.take()` 拿到 `None` 就走全新分配），兜不住。

实现细节：Swift 6 禁止在 async 上下文用 `DispatchSemaphore.wait`（会占据协作线程），故写成 actor `PreviewDecodeGate`（挂起而非阻塞，
排队中被取消的任务不会占槽）。**第一版记账有漏**：被取消的等待者苏醒后不计数，会永久漏掉一个槽位；改为「waiters 不占 permit，
苏醒必然意味着某次 release 已把 permit 交给你」的记账后可由构造证明守恒。

**验证（真实 FFI + 真实仪表）**：合成按键无法进入 key window（见下），故直接驱动真实解码路径
（`clipboard_init_with_threshold_and_favorites` + `clipboard_decode_preview_by_db_id`，跑在真实库副本上），用应用自己的 `rust.preview.decode` span 度量。
10 轮：**gate ON 峰值恒为 2**；gate OFF（修复前）为 4–9（均值 6.1）。
因果用**上限扫描**确认：limit=1→恒 1、limit=2→恒 2、limit=4→恒 4。旁证：OFF 的 p50 也更高（75–91ms vs 71ms），即不受限时互相拖慢。

**踩坑（本轮最重要的教训）**：第一版并发度量写成 `spans.filter { 与区间 i 相交 }.count`，数的是「相交数、且含自身」，
不是「同时在场数」。它让 gate=2 的构建报出峰值 3–4，与设计矛盾，我一度准备当 bug 深挖。改成扫描线求最大深度后峰值精确等于上限。
**采样点自身也会错**——最终结论只能来自手工核验过原始区间的那一次。

### ⑦ 日志无轮转且跨构建混装（会直接误导基线）

`/tmp/copyattach_debug.log` 是 append-only，三个写入方（Swift `dup2` 的 stderr、Rust 逐记录 `emit`、Rust error log）都不轮转。
这不只是磁盘卫生：分析器读整个文件，旧构建的 span 与新构建无法区分。实测症状——全局 `popup.show` 报 **p95 561ms / max 733ms**，
而按 pid 过滤到当前构建只有 **p50 53ms / max 118ms**；更糟的是 `popup.build_hosting`（源码里已不存在，`grep` 返回空）仍出现在统计里。

修法：① 启动时按 4MiB 轮转为 `.1`，位置在 `dup2` **之前**（否则 stderr fd 会指向被移走的 inode）；Rust 逐记录路径**不**轮转，只加注释说明原因。
② 分析器把**全部聚合**（不只验证记录）按 dominant pid 切分，并在报告头声明被排除的记录数。

**验证（真实 GUI 路径，完整）**：把日志填到 4.92MB → 重启 → 归档为 `.1`；新日志里**有 `[ClipboardManager]` stderr 行**
（证明 `dup2` 指向新 inode）；新日志 `Malformed: 0`、门禁 PASS；归档日志输出「覆盖 pid 80167，排除 17297 条其他进程记录」。

### 本轮方法论教训（两条都是我自己的工具出错，不是产品问题）

**a. 验证手法破坏了被测前提。** 起初用 `perf/collect.sh launch` 带 `COPYATTACH_PERF=1` 直接启动二进制，
结果 app **继承了调用者的沙箱**，连真实 DB 都写不了（日志刷 `attempt to write a readonly database`、后端起不来、
弹窗永远打不开，我因此误以为「`open` 不触发 toggle」）。正确做法是 `open -a`（由 launchd 拉起、不继承沙箱）
＋ `defaults write cc.wonaren.copyattach PerfTracing -bool true`（`open` 不继承 shell 环境变量）。
这与本文「从 CLAUDE.md 移入的细节」里「覆盖 HOME 启动 GUI」是同一类错误：**测试手法必须先确认不改变被测对象**。

**b. 合成按键无法进入 key window（已实测，非推断）。** 三种方式全部失败：`CGEvent.post(tap:.cghidEventTap)`（0 条记录）、
`postToPid`（120 次方向键 0 次生效）、AppleScript System Events（TCC `-10004`）；`AXIsProcessTrusted=false`。
判别实验：弹窗**确认打开**、`isActive=true`、最前台为本应用的前提下，投递 Escape **也不产生 `popup.close`**
（而此前它确实成功记录过 2 次 `popup.close`）。

**由此遗留：本轮未验证的那一部分。** 「弹窗内连按方向键」这一层的端到端**仍未实测**；已验证的是其下层真实 FFI 解码路径 + 门闸
（10/10 峰值 2）以及上限扫描的因果。这条缺口只能用真实键盘补。
同理，③的 29 个「认领被拒」分支从未被触发过（`madvise failed` 实测 0 次），属未验证的风险面而非已修缺陷。

### 最终校验

`cargo clippy --all-targets -- -D warnings` 干净；`cargo test --lib` **123 passed / 0 failed**；Swift 全量 `-typecheck` 通过；
版本 `0.105.7-dev`（只动 patch 位）。新增文件 1 个（`SwiftApp/Backend/PreviewDecodeGate.swift`）。

## 从 CLAUDE.md 移入的细节（0.115.2-dev，2026-12-04）

CLAUDE.md 精简为规则与坑后，原文的实测数据、机制细节与事故记录原样保存在此（已按代码校正过时数字）。

### 验证事故记录

**任何「已修复 / 已确认 / 原因就是 X」的结论，必须在真实路径上有实测证据；否则只能表述为假设。**
- 在隔离环境验证替身（单独构造一个 `NSItemProvider`、手写剪贴板样本、脱离调用链跑一个函数）**不构成验证**——被测的必须是真实调用路径本身。踩过的坑：曾单独验证 provider 能注册 5 种 UTI 就宣布拖拽修好，但 SwiftUI `.onDrag` 这条真实路径根本没测，实际未修好。
- 调试采样点自身也可能错。踩过的坑：读 `NSDragPboard` 得到「拖拽无数据」的假象——现代 macOS 拖拽剪贴板实为 `Apple CFPasteboard drag`，前者恒为空。**先证明观测手段有效（能观测到已知为真的现象），再采信它给出的「没有」。**
- 报「已修复」前必须能回答：改动前失败、改动后成功，两次都在真实场景里观察到。做不到就明说「尚未实测」。
- **并发/竞态类问题单次运行不足以下结论**。踩过的坑：`src/tests/backend.rs` 与 `src/tests/soft_delete_real.rs` 各持一份 `Once` 初始化并争抢进程级 `Backend` 单例，6 次运行中 3 次失败（105/109），单跑一次全绿就提交了。**这类验证要连跑多次（≥8 次）并观察失败率**，不能以「这一次是绿的」收尾。
- **验证手法本身可能破坏被测前提**。踩过的坑：① 早期用覆盖的 `HOME` 启动 GUI 测内存导致环境路径失真；现在数据库隔离统一走 `COPYATTACH_DATA_DIR`（见下文）；② 用每 500ms 新开一个 SQLite 连接轮询 `user_version` 来判定迁移结束——对一个 188MB 的库反复建连，把它自己注入了被测的常驻内存，得出前后矛盾的稳态数字；③ 起第二个 GUI 实例被单实例守卫直接 `exit(0)`，采样到的「进程消失」毫无意义。**观测动作不能改变被测对象；判定结束优先靠日志标记而非副作用式探询。**
- **做任何会写库的实测前，必须先备份真实库**（硬约束）。踩过的坑：测连续删除动画时直接对真实库长按 `⌃⌫`，执行了 765 次删除；撤销上限默认只保留 1 条，`purge_expired_deleted_rows` 会把上一条载荷行硬删，**三个月的历史不可恢复地丢失**。备份命令（`sqlite3 .backup` 走在线备份 API，自动处理 WAL，不需要先 checkpoint）：
  ```bash
  DB="$HOME/Library/Application Support/CopyAttach/history.db"
  BK="$HOME/Library/Application Support/CopyAttach/backups/history_backup_$(date +%Y%m%d_%H%M%S).db"
  sqlite3 "$DB" ".backup '$BK'"
  sqlite3 "$BK" "select count(*) from clipboard_history;"   # 必须与当前库一致才算备份成功
  ```
  **删除、清空、批量导入、迁移这类不可逆操作尤其必须先备份**，并在动手前确认备份行数与当前一致。

### 内存测量数据

看内存只认 `vmmap -summary` 的 `Writable regions` 行，不要用 `footprint` / 活动监视器的单值：

```bash
vmmap -summary $(pgrep -f 'CopyAttach.app/Contents/MacOS/CopyAttach') | head -16
#   written     = phys_footprint 的来源（脏过的页，含已被压缩换出的）
#   resident    = 真正占用 RAM
#   swapped_out = 已被系统压缩换出
```

- `phys_footprint` 把**已压缩换出的页照样算作脏页**：实测长期会话 `resident` 仅 ~20MB，`phys_footprint` 却是 95–104MB（~70MB 在压缩器里）。两者差很大 = 账本问题，不是回收问题。
- 稳定底线 ~36–44MB：干净空闲 19–22MB，首次开弹窗一次性 +~13–25MB（视图图，之后多轮开关零累积）。再往上的两个已实测来源：瞬时大图解码（~20MB 池，页已标记可回收、不计入 footprint）与 `NSWorkspace` 查询把 ~12MB LaunchServices 数据库拉进进程。构成与数据见 `docs/engineering-notes.md` 的「内存基线的真相」。
- **删除/撤销不产生常驻内存**(0.109.2 起)：删除只是在 `clipboard_deleted` 侧表写一行（行号 + 时间戳 + 收藏标记），**载荷行一个字节都不动**——因此既没有落盘临时文件，也不读 blob。实测（34 条 demo 库、含 3 张 ~4MB 截图，`vmmap -summary` 的 `Writable regions`）：删 34 条 `written` **320K → 320K（+0KB）**；撤销 34 条 `written` **+32KB**、`resident` 增长 28MB 但全部落在 `Malloc Large (Reusable)`（已 `mark_pages_reusable`、不计入 footprint）；再连续 3 轮删除/撤销 `written` **零增长**（352K 恒定）。早期「载荷落盘到 `$TMPDIR/CopyAttach/Undo/*.bin`」的 1 步栈已整体删除。
- `malloc_zone_pressure_relief` 不要加：实测它收不回任何东西——进程内 4 次调用、以及「512MB 已释放的 1MB 块仍计入 footprint」的合成场景，全部返回 `0 bytes`。
- **缩略图迁移是一次性内存事件**（0.105.1 起，`METADATA_VERSION = 4`，`user_version < 4` 的库首次启动触发一次；`< 3` 先跑 hash 迁移、`< 4` 跑缩略图迁移）：真库 137 行 release 实测峰值 79MB、稳态回落至与 no-op 相当（~9–18MB vs ~8.7MB），完成后不再发生。它不是常驻泄漏；若在「刚升级后」看到后台内存偏高，先确认 `metadata migration complete` 日志是否已出现。实现细节与三条踩坑（绕过 madvise 契约、每行新建 blob、借用捕获池）见 `docs/engineering-notes.md`。

### Rust 关键机制

**关键机制**（详细原理见 `docs/engineering-notes.md`）：

- **两阶段图片捕获**：Phase 1 同步 hash + 缩略图并排队；Phase 2 异步完整 PNG 编码，SQLite 提交后发布到列表（单槽有界队列背压，防内存无界增长）
- **内存治理（0.99.10 起）**：启动不读剪贴板；图片捕获按固定类型优先级 PNG→TIFF→JPEG→GIF→WebP→BMP 取第一个存在的表示（**只按类型优先级，不比较各表示的体积**）；Phase 2 编码 scratch 复用；空闲池页标记可回收（`madvise MADV_FREE_REUSABLE`）；预览解码走 Rust 而非 ImageIO；自研 u8 resize 替代 `imageops::resize`（避免 f32 中转）。**改任何大缓冲路径前必读 `docs/engineering-notes.md` 的 madvise / claim 契约章节**
- **收藏落库（0.108.5 起）**：`clipboard_favorites(entry_id)` 表是唯一权威。自动清理阈值按所有活行计算，收藏和快捷槽位条目受保护。`load_history_from_db` 先为受保护条目保留名额，再按剩余名额加载最新普通条目。受保护条目本身超过阈值时仍全部保留。打包快照（v3）每行 `flags` 同时编码 `favorite`（bit 0）与 `quick_slot` 1~9（bits 1~4）。Swift 的 `favoriteIds` 只是快照的镜像，**不要**再写回 UserDefaults，也不要在列表发布时剪枝
- **检查更新（`Update/UpdateChecker.swift`）**：GitHub `releases/latest` HEAD（实测 0.2–0.5s，权威且零字节）与 healthz（实测 3.9–10s，仅为 GitHub DNS 不可达时兜底）**并行竞速**，取最快成功者；结果持久化缓存 15 分钟，About 首屏直接渲染缓存、过期才后台复检。旧实现串行「healthz 6s 超时 → GitHub」，把每次检查都拖到 5s 以上
- **弹窗内更新按钮（`Update/UpdateBadge.swift`）**：filter 行右侧，仅**真实升级**时出现（`UpdateChecker.isUpgrade`：`current` 带 `-dev` 后缀时一律算有更新——开发版不是发布产物；正式版按数值比较）。点击后同一位置变「下载中 N%」→「安装中…」，进度用 `monospacedDigit` + `fixedSize` 防止 chip 行抖动。检查时机是启动读缓存 + 每次开弹窗若缓存超 15 分钟则后台刷新（`UpdateBadge.refreshIfStale`，另有 `lastAttempt` 节流）。设置页「关于」标签的红点由 `hasUnseenUpdate` 驱动，看过一次写入 `SeenUpdateVersion` 后消失。
- **菜单栏图标找回提示（`Popup/MenuBarHintChip.swift`）**：`ShowMenuBarIcon` 为 false 且 `MenuBarHintDismissed` 为 false 时，筛选栏右侧出现 assist chip「恢复菜单栏 ×」，点主体把 `ShowMenuBarIcon` 置 true，点 × 写入 `MenuBarHintDismissed`（设置里重新打开菜单栏图标会清掉该标记，下次再隐藏仍会提示）。**文案必须短**：筛选行已有 6 个筛选 chip，加宽到「菜单栏已隐藏 + 恢复 + ×」实测会把右侧更新徽标挤出 500pt 窗口边界（`↑ v0.115.` 被裁断）。空列表状态也复用同一个 chip。
- **更新完成小窗（`Update/UpdateCompleteWindow.swift`）**：`UpdateDownloader.install()` 在替换 bundle 后写 `PendingUpdateVersion`，并在下载开始时抓取 GitHub Release `body` 存 `PendingUpdateNotes`；下次启动 `AppDelegate.showPendingUpdateCompletion()` 剥离 `-dev` 后缀按 `currentBase == pending` 精确比对才弹窗（版本不匹配就丢弃，避免手工改 defaults 造成误报）。日志从本地读、不依赖网络，取不到就明示「更新日志暂不可用」。Esc 与关闭按钮都关窗，不自动消失。
- **db_id 不变量**：内存条目的 `db_id` 必须指向 DB 中该条目的行，且赋值使用该条目的写库结果、绝不按头部位置
- **Suppress re-capture**：select_and_paste 通过 `pending_self_write` 标记自身写入，监控线程跳过匹配的 changeCount
- **undo 删除（软删除，0.109.2 起）**：删除 = 在 `clipboard_deleted` 侧表插一行 `(row_id, entry_id, deleted_at 微秒, was_favorite, was_slot)` + 删掉该条的 `clipboard_favorites` 与 `clipboard_quick_slots` 行；载荷行留在 `clipboard_history` 原地不动。撤销栈因此**由数据库派生**，没有内存栈、没有临时文件——深度只受保留期（`UNDO_RETENTION_SECS` 7 天）与**可配置上限**约束。上限编码在 `clipboard_meta.undo_budget_bytes` 单个 i64（键名沿用）：`>0` = 字节预算、`<0` = 条数上限（`-N`，即保留 N 条）、`0` = 不限制；**默认 `DEFAULT_UNDO_LIMIT` = -1（1 条）**，设置页可选「1 条 / 16MB / 64MB / 256MB / 不限制」；超限按 `deleted_at` 升序丢最老的删除。**淘汰前必须先问用户**（`UndoEvictionWarningDisabled` 默认 **true**，即默认不提醒）：`clipboard_undo_eviction_preview` 在删除**之前**算出会挤掉几条（删除后就没得报了），Swift 侧据此弹「继续删除/取消 + 不再提醒」。撤销 = 读回该行载荷 → 走 `insert_entry_to_db` + `delete_matching_entry`（dedup）→ 删掉旧行 → 按 `was_favorite` 与 `was_slot` 恢复收藏和快捷槽位（目标槽位未被他人占用时），因此「删 A → 再复制 A → 删 A → ⌘Z×2」只留一行，重启也不重复（旧实现不去重，会留两行）。**侧表而非列**是实测决定的：`UPDATE clipboard_history SET deleted_at=?` 会整行重写，图片行的多 MB blob 被读出来再写回，34 次删除实测 +24MB 滞留 RSS（`shrink_memory` 不回落）；换成侧表后同样的 34 次删除是 **+0KB `written`**。所有活行查询用 `id NOT IN (SELECT row_id FROM clipboard_deleted)`（`load_history_from_db` / `trim_db_history` / `search_history` 的 FTS+LIKE+metadata 三路 / `set_favorite` / `update_entry_custom_label` / `clipboard_get_storage_breakdown` / 备份导出与合并）。`clipboard_clear_history` 与备份覆盖恢复都硬删（**含 `clipboard_deleted` 侧表行**，两者的确认框都承诺「无法撤销」）——侧表按 `row_id == clipboard_history.id` 寻址，恢复会按归档自己的 id 重写该表，残留侧表行会把一条刚恢复的条目变成「已删除」。

### Swift 前端结构与 FFI 模式

**LSUIElement agent app**：`Info.plist` 设 `LSUIElement=true`，无 Dock 图标，只以 MenuBarExtra + 浮动 NSPanel 存在。级联后果：① 它不是合法粘贴目标——`CGEventPostToPid` 的目标 pid 绝不能是自身；② nonactivating panel 上浮期间 agent 收不到 `applicationDidBecomeActive`，预览捏合手势需 `NSApp.activate(ignoringOtherApps:)` 真实激活；③ 主弹窗与设置窗用 `.titled + .fullSizeContentView` 隐藏标题栏以拿到系统圆角（其余面板仍为无边框 NSPanel）。

```
SwiftApp/（共 75 个 .swift 文件）
  ├── CopyAttachApp.swift              ← @main, MenuBarExtra, 单实例守卫
  ├── ClipboardBackend.swift           ← Rust FFI 封装，ObservableObject，快照/历史变更等待器
  ├── HotkeyManager.swift              ← Carbon + NSEvent 双注册，录制模式
  ├── ColorTheme.swift                 ← 深色/浅色颜色体系
  ├── App/AppDelegate.swift            ← 生命周期, 弹窗(500×720)/设置窗(窗口 520×712、内容 520×680)管理, 启动时 dup2 stderr → 日志
  ├── Hotkey/                          ← 快捷键配置与全局槽位拦截（2 文件：HotkeyConfig / QuickSlotEventTap）
  ├── Settings/                        ← InlineSettingsView（10 文件：6 标签页 通用/功能/快捷键/存储/忽略/关于 + JustifiedParagraph / QuickSlotSettings / SheetDismissHelper）
  ├── Onboarding/                      ← 核心操作引导（5 文件：引导模型/浮窗卡片/聚光灯遮罩）
  ├── Queue/                           ← 粘贴队列（6 文件：状态管理/HUD窗口/HUD视图/CGEventTap拦截器/批量派发/批量HUD）
  ├── Popup/                           ← 主弹窗（21 文件：菜单栏找回提示/内容/窗口/事件/SwiftUI列表行/日期分组/行内备注/长文本/拖拽/批量拖拽/右键菜单/标签过滤/预览/动作/快捷槽位拨盘）
  ├── Preview/                         ← 预览与钉图窗口（8 文件：窗口/内容/底栏/布局/缩放/预览表面/钉图 PinWindow/贴边 PinDock）
  ├── Backend/                         ← 数据模型与缓存（6 文件：ClipboardItem / ImageDecode / AppIcon缓存 / PackedSnapshot / PasteDeliveryMode / PreviewDecodeGate）
  ├── Stress/                          ← 压力测试面板与视图模型（2 文件，依赖 STRESS=1 构建）
  ├── Update/                          ← 更新检查（并行竞速 + 缓存）、弹窗更新按钮、更新完成小窗与下载（4 文件，GitHub 优先，蓝奏云兜底）
  └── Utility/                         ← 工具与埋点（6 文件：AppleMotion / ClipSound / DebugLog / VisualWidth / PerfTrace / PerfSelfCheck）
```

**关键 FFI 模式**：

- **Snapshot API**（`clipboard_snapshot_acquire/release`）：Swift 批量读取时一次性加锁构建紧凑快照（`SnapshotRow`：类型/id/时间戳/label/source/图片尺寸 + preview，**不含全文**），后续无锁访问。新功能优先用此 API
- **稳定 ID**：`entry_id`（u64，AtomicU64 单调递增），用于 `select_and_paste_by_id`，避免数组索引竞争
- **图片加载**：缩略图走 `clipboard_get_image_thumb_by_db_id`（仅 SQLite 读），后台用 ImageIO 降采样到**行显示框**（460×46pt，按屏幕 backupScale 换算像素；Rust 端存储 blob 仍按 2× 上限 920×200 生成，无需迁移）后存入 `NSCache`（countLimit 120、8MB，cost 按实际解码尺寸计），**弹窗关闭不清空**（跨会话保温：清空会让每次打开都冷启动，首屏行先渲染占位符；实测命中率 0%→92%、占位闪烁 2 行→0，内存无变化——缓存本身仍有界且随内存压力驱逐）。只有真正使行失效的路径才清空：清空历史、撤销删除、恢复备份。**预览缓存（0.111.16 起）**独立于列表缩略图，2 项预算，只在本次历史弹窗会话内复用；弹窗与设置「快捷键」页共享引用计数的会话，最后一个宿主关闭时才清空，反向打开关闭动画沿用原会话。缓存与会话标识在 MainActor 管理，每次 await 后检查取消和会话身份，旧解码结果不能重新入缓存。**预览像素直接解码进 IOSurface（0.113.4 起）**：`clipboard_preview_dims` 算出目标尺寸 → Swift 创建 `IOSurface`（BGRA）→ `clipboard_decode_preview_into` 流式解码写入其内存（含行 stride）→ `layer.contents = surface`。**不要改回 CGImage/NSImage 路径**：实测同一张 2214×1440 预览图，CGImage 会被 CoreAnimation 额外复制两份（进程 footprint 46MB），IOSurface 只有表面本身（21MB），且这些复制页永不归还，是「越用内存越高」的根源。预览解码不用 ImageIO；预算是 `min(源最长边, max(显示尺寸×scale, 2048px))` —— **2048px 是缩放下限（floor），不是上限**，实测交付缓冲的 `max_dim` 常见 2066–2348。`clipboard_get_image_full_by_db_id` 是另一条路（**仅 SQLite 读，没有任何内存层**），只用于 GIF 预览兜底与右键「复制图片」，不是预览主路径。**显示框是矩形而非「最长边」**：扁图由宽边限制、竖图由高边限制，按长/短边匹配会让竖图纵向溢出（曾实测 1362×1774 → 200×260 超出 200 高）。
- **记录侧边悬浮预览（0.110.6 起，0.112.1-dev 扩展）**：图片行压缩到约两行文本高度（只保留 46pt 缩略图，不附尺寸文字）。侧边预览支持两条入口：**鼠标悬停**（180ms 延迟，横向移入气泡有 220ms 宽限期）、**键盘 `↑ / ↓` 切换选中行**（180ms 延迟，已打开时立即跟随；初始打开默认选中首行不触发）；通过 `HoverPreviewSource`（`.mouse` / `.keyboard`）隔离双轨，防止滚动或鼠标扫过中间行劫持/关闭键盘气泡。任意来源的气泡在 3 秒后自动淡出关闭（`0.32s`、缩放 `0.94`、模糊 `10pt`），鼠标移入气泡暂停计时、移出后重新计时。设置 → 功能提供「侧边悬浮预览」两个总开关（`TextSidePreviewEnabled` 默认关、`ImageSidePreviewEnabled` 默认开），关闭后两条入口均禁用。图片气泡读 `thumb` / `previewImageAsync(300pt×屏幕 scale)`（`miniMaxWidth = 300pt`）；文本气泡直接渲染快照里的 `preview`（≤256 标量，**零 DB 读取**），320pt 宽、最多 6 行、尾部省略。**悬停气泡时左上/右下浮现直角裁剪标记**（纯图形提示，无文字；由 `PreviewHostingView` 的 NSTrackingArea 驱动 `PreviewHoverState`；mini 的图片是 `SurfaceImageView`（`layer.contents = IOSurface`），实测 SwiftUI 覆盖层仍渲染在其上（0.113.4 验证））。点按气泡或对选中气泡按 `Space` 把同一个 NSPanel 形变为中央 `.large` 大预览（动画期间保留气泡内容，0.24s `.easeInEaseOut` 放大，`completion` 里才安装大预览并 `NSApp.activate`）。大预览关闭动画与 popup 同款（窗口 alpha 0.15s easeOut + 内容 scale 1.04 / blur 16pt / opacity→0，由 `PreviewDismissState` 驱动）。**大预览单击退出规则统一**：`Space` 直接打开（`openPreview`）与侧边展开（`expandHoverPreview`）均传入 `onDismiss`——图片未缩放时单击画面关闭；文本预览 `onTap` 非空（置 `isSelectable=false`）并在 mouseUp 关闭。`hoverPreviewSuppressed` 在 dismiss / 编辑备注 / 大预览 / 引导激活 / 模态面板 / 拖拽 / 弹窗非打开态时抑制，不抑制粘贴队列。**键盘轨的气泡更新滞后一帧**：`scheduleKeyboardPreview` 在 `selectedIndex` 赋值后同步执行，此时 `selectedRowAnchor` 仍是上一行的锚点，所以「气泡已存在但锚点不匹配」的分支直接 `return`、保留旧气泡；随后 SwiftUI 重渲染令 `anchorRowArmed`（`isSelectedRow && (keyboardPreviewTargetId != nil || hoverPreviewSource == .keyboard)`）为真，preference 带新锚点回调 `handleSelectedRowAnchorUpdate`，守卫 `keyboardPreviewTargetId == entryId` + `selectedItemId == entryId` + `hoverPreviewShowTask == nil` 全过后才换内容。实测连按 ↓ 时锚点每次落后一行、下一帧追上；选中行滚出 LazyVStack 视野时锚点短暂变 nil（`selected=150` → `id=-1` → `id=150`）由 `scrollTarget` 滚回。**不要在这个分支里加 `closeHoverPreview()`**——锚点滞后是常态，加了会让每次按方向键都关掉再重开气泡。
- **两阶段粘贴（prepare_paste_by_id + send_paste）**：`delivery_mode` 0 = 光标处插入、1 = 仅写剪贴板（`PasteDeliveryMode`，设置里可切）。先按 entry_id 查 history（未命中直接 return 0）→ 仅 mode 0 查 accessibility 权限（未授权直接 return 0；mode 1 无需授权）→ DB 加载正文/图片 blob（失败显式 return 0，不兜底）→ 写剪贴板（设 pending_self_write）→ DB write-through → move entry to top → mode 1 返回 1（Swift 不调 send_paste，`.copied`），mode 0 返回目标 pid（无目标 pid 返回 -1：内容已在剪贴板，只跳过击键）；Swift 侧先关闭并失焦弹窗（dismiss）避免 panel 保持 key window 截断击键 → 调 send_paste(pid) 发送 Cmd+V。**权限检查必须早于任何剪贴板写入**——写入会替换用户剪贴板，未授权时的写入等于毁掉用户内容却永远粘贴不成。**图片粘贴走唯一的文件路径模式**：先写 `$TMPDIR/CopyAttach/Paste/` 临时 PNG，剪贴板放 `public.file-url`（Finder 复制文件同款）再 Cmd+V
- **粘贴目标 pid 不变式**：Cmd+V 投递给 `source_app.pid`（由 `NSWorkspace.didActivateApplicationNotification` 事件驱动更新，不轮询）。该 pid 必须是用户打开弹窗前的 app，绝不能是 CopyAttach 自身
- **粘贴后必须归还前台**：预览会强制 `NSApp.activate`（捏合手势只投给最前台 app），而系统**不会**自动归还 —— 不归还的话 Cmd+V 仍能投进目标 app（内容进去了），但该 app 留在后台，光标回不到输入框。`selectItem` 粘贴后调 `ClipboardBackend.restorePasteTargetFocus()`；它只在 `NSApp.isActive` 为真时才动手，所以从不激活的普通路径是 no-op
- **全局快捷槽位（`Hotkey/QuickSlotEventTap.swift` + `Popup/QuickSlotDialWindow.swift`）**：弹窗内按 `右 ⌘` 弹出 100×100 九宫格环形拨盘（`QuickSlotDialView`），按 `1~9` 绑定/解除槽位；弹窗关闭时 `QuickSlotEventTap` 在独立 `.userInteractive` 线程跑 `.defaultTap` + `CFRunLoopSource`（持 `ProcessInfo` activity assertion），结合 `UCKeyTranslate` 与 `kTISNotifySelectedKeyboardInputSourceChanged` 正确识别 Shift 数字键，并在 `.tapDisabledByUserInput` 后轮询 `IsSecureEventInputEnabled()` 待安全输入结束后恢复。设置 → 快捷键的「全局快捷键」卡片内含 9 格单行槽位（只显示数字，绑定为蓝底实线、空位为虚线）：拖拽交换、拖到垃圾桶解除、点击用原生 `.popover` 复用 `PreviewContent`（`embedded: true` 去掉自绘 14pt 圆角与 3pt 内边距，改铺不透明 `popupBackground`，否则会透出 popover 材质下的文字）预览内容；交换成功后两格的内容标签会相向滑动（0.26s，减少动态效果时只淡出）提示内容已互换。**`ImageDecode` 的预览 session 必须挂在 `QuickSlotSettings` 上**（`.onAppear`/`.onDisappear`），不能挂在单个 popover 上——挂 popover 会让每次开关都作废缓存、重复解码（实测 20 次开关触发 20 次 Rust `preview_decode`；改挂组件后 20 次只解码 1 次）。
- **粘贴队列（`Queue/`）**：在列表按 `⌘C` 只维护一个有序数组（序号徽标在视图侧由 `orderMap` 派生，不再存第二份顺序），不写剪贴板、不触发 `monitor.rs` 重新捕获置顶；回车启动顺序取用：先按当前快照剔除已失效条目（`pruneStaleEntries`，对空快照不做剔除）→ 再启动 `QueueEventTap`，成功才允许 dismiss 弹窗展开胶囊 HUD；取用阶段通过 `ClipboardBackend.pasteEntryById` 走规范两阶段粘贴，返回 `PasteOutcome`：`.pasted` 前进、`.keystrokeNotDelivered` 前进并提示（内容已在剪贴板，重试会重复粘贴）、`.entryUnavailable` 跳过并提示；`QueueEventTap` 吞掉物理 ⌘V（修饰键精确匹配，`⌥⌘V` 等组合一律放行；`⇧⌘V` 触发 `skipCurrent()` 跳过当前条目），合成事件按**事件来源**（`eventSourceUnixProcessID`）识别而**不是时间窗**——实测 `CGEventPostToPid` 事件根本不进 session tap，Esc 单次一律放行给目标应用、**连按两次**才退出队列；闲置看门狗 3 分钟；`clear()` / `cancel()` 强行保证同时拆除 Tap 与 HUD。
- **批量拖拽（`Popup/BatchDrag.swift` + `Queue/BatchDispenseRunner.swift`）**：队列 ≥1 项时，拖动队列中任一行 = 走派发器（按徽标顺序）。1 项也走这条路，是为了给「落点根本不收文本 drop」的应用（VS Code 终端只认 `Files`/`ResourceURLs`，没有 `text/plain` 分支）留一条送达方式——把该项加入队列后拖它即可。**拖拽载荷是空占位，一条内容都不走 drop**——实测接收方会选中 drop 刚插入的内容（文本：AX selection `loc=0 len=9`；图片：TextEdit 附件数 1 而非 2），紧随其后的 ⌘V 会把首条**替换**掉。所有条目统一由派发器经 `prepare → send_paste(落点 pid)` 送出（settle 250 ms、间隔 150 ms）。落点判定 = 弹窗外 `AXUIElementCopyElementAtPosition` 命中的顶层元素（返回该元素 owner pid；菜单栏/非 regular app/AX 无元素一律明示拒绝）。**旧的「前台应用 + 窗口几何」已废弃**：实测前台是 Finder、TextEdit 可见窗口在 (1200,300) 时，旧判定只查 Finder 的窗口（161..1081）→ 直接 no drop target，用户拖到可见的 TextEdit 什么都不会发生。落点应用不是前台时显式 `activate()` 并轮询确认 frontmost（最多 ~500ms）后再派发——空载荷常被 drop 拒绝，目标不会自己激活。派发前必须关闭弹窗（panel 为 key 时微信丢短粘贴）；已发送条目在整批结束时出队（不是逐条）；失败保留剩余项（`pendingBatchRetry`，下次打开历史保留一次可重试），主动打开历史取消则清空。**HUD 只说「已发送」**：`CGEventPostToPid` 成功只证明事件已投递，不证明目标消费了 ⌘V。
- **弹窗开闭打断状态机**：弹窗通过 `LifecycleState`（`closed`/`opening`/`open`/`closing`）管理生命周期，快速连续敲击快捷键在 `closing` 阶段触发 `reverseToOpen()`，直接将当前半空 alpha 平滑插值拉回 1.0 并恢复焦点，免除冷启动与视图重建闪烁。
- **弹窗背景材质与不透明度（0.112.3-dev 起）**：主弹窗与设置窗都铺了 `NSVisualEffectView`（弹窗 `.popover`、设置窗 `.underWindowBackground`，均 `blendingMode = .behindWindow`），窗口本身 `isOpaque = false` + `backgroundColor = NSColor(white: 0, alpha: 0.001)`。**不能用 `.clear`**：`.clear` 会让 AppKit 走「无背景」分支、丢掉系统圆角（实测半径 14pt 的普通 continuous 圆角，而系统是 16pt 超椭圆 squircle）；`alpha = 0.001` 保持窗口不透明性判定为「有背景」从而拿到系统圆角，视觉上仍是全透明。圆角本身**不要自己画**：去掉 `contentView` 上的 `cornerRadius`/`masksToBounds` 与 SwiftUI 根视图的 `clipShape`，全部交给窗口。`NSHostingView` 在 `.titled` 窗口上会拿到 32pt 顶部安全区，必须 `hosting.safeAreaRegions = []` 否则内容整体下移。`.titled` 窗口还让 AppKit 认为标题栏区域可拖动——`PopupHostingView` 需 `mouseDownCanMoveWindow = false`，否则在搜索框里划选文字会拖走整个窗口。**主题里因此有两个背景 token**：`popupBackground` 恒为不透明纯色，只给**有材质垫底**的表面用（主弹窗）；`popupBackgroundSolid` 保留原本的半透明值，给**没有材质**的独立面板用——大预览、更新完成窗、引导卡、快捷槽位拨盘。改动 `ColorTheme` 的 popup 背景时两边都要动，否则这些面板会突然变成纯色。**无边框的预览窗（大预览 / 侧边预览）拿不到系统圆角**：它们必须保持 `.borderless`（改成 `.titled` 会让弹窗 resign key 而关闭），因此由 `SquircleMaskView` 用 `CAShapeLayer` 自行裁剪。形状统一走 `PreviewShellGeometry`（`Preview/PreviewWindow.swift`）：**macOS 26+ 用 `ConcentricRectangle(.fixed(r))`，回落 `RoundedRectangle(.continuous)`**——两者实测逐像素等价（80pt 角框 / 8x 采样 diff = 0），所以不需要两套参数。半径常量 `PreviewShellGeometry.cornerRadius = 20`：**这是在本机 macOS 27.2.1 实测出来的**（起一个纯白 `.titled` 窗口、无阴影，2x 截图量角，系统窗口角 dx0 = 22.5pt；对 `.continuous` 扫 r=17…24，r≈21 的 rmse 最小 0.86pt，r=20 为 0.95pt，取 20 与旧值连续）。旧的 `squirclePath(radius: 19, exponent: 2.4)` 手写路径已删除：它量出来的 dx0 = 16.5pt、rmse 1.80pt，比系统小 6pt，与图片下沿的 `.continuous` 也不是同一形状（同一角框 diff 1.37%、最大错位 5.12pt，就是之前那圈「不齐的边」）。**改这个半径前先重测系统窗口**，不要凭手感调；`PreviewShellGeometry.cornerRadius` 是窗口遮罩与图片下沿的**唯一来源**，两处必须同形。快捷槽位预览走原生 `.popover`，圆角由系统提供，不要自绘。不透明度由 `@AppStorage("PopupBackgroundOpacity")` 控制（默认 `0.7`，范围 `0.30...1.0`，步进 0.1），只作用于主弹窗的 `theme.popupBackground.opacity(...)`；`accessibilityReduceTransparency` 或 `colorSchemeContrast == .increased` 时强制 1.0 并禁用滑杆（设置页的预览条与百分比标签走同一个 `effectivePopupBackgroundOpacity`，不要直接用原始值）。
- **减弱动态效果（Reduce Motion）**：所有动画统一走 `Utility/AppleMotion.swift` 的 `ReduceMotion`，**不要在调用点各写一遍判断**。`AppleMotion.snappy/smooth/tactilePress` 在开关开启时自身返回 `nil`，调用点写法不变；位移/形变/淡入淡出类走 `ReduceMotion.duration(_:)`（窗口 frame、展开动画、alpha 淡入淡出）与 `ReduceMotion.transition(_:)`（`scale`/`move` 过渡降级为 `.opacity`），缩放/模糊走 `ReduceMotion.scale(_:)` / `ReduceMotion.blur(_:)`，`symbolEffect` 走 `.reduceMotionSymbol(_:value:)`（`SymbolEffectOptions` 没有 `disable`，只能整体不施加）。**alpha 淡入淡出也要归零**——第一版按「交叉淡化替代位移」保留了 0.2s 弹窗淡入，用户开了开关仍能看到动画。**开关 = 设置「通用 → 关闭动画」（`ReduceMotionState.manualKey` = `ManualReduceMotion`，默认关）或系统「减弱动态效果」，任一为真即生效。**系统值取值必须读 `CFPreferencesCopyAppValue("reduceMotion", "com.apple.universalaccess")`**：`NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` 与 `@Environment(\.accessibilityReduceMotion)` **两者都在进程内缓存到退出**（实测翻转偏好后轮询 8s 恒为旧值；后者连新建的 `NSHostingView` 视图树也读到旧值），必须重启 App 才生效。**也不能只靠 `accessibilityDisplayOptionsDidChangeNotification` 刷新**——实测用户从系统设置打开开关后通知未送达、弹窗依旧带动画；现用 250ms TTL 缓存（`ReduceMotionState.current()`，`NSLock` 保护，命中 37+16ns / 未命中 314–499ns），完全不依赖通知。**`.titled` 窗口（主弹窗、设置窗）还有系统自带的出场缩放**（实测 ~80ms 内 1.015→1.0），不经过 `ReduceMotion`，必须在 `orderFront` 前设 `animationBehavior = ReduceMotion.isOn ? .none : .default`。**窗口 frame 动画不能只把时长设 0**（0 时长仍走动画事务，completion 会晚一拍），要直接 `setFrame` 并同步调 completion；**`CABasicAnimation` 时长设 0 会被当成默认 0.25s**，须移除动画直接落终态。**设置页二级弹层不能用 `.sheet`**：macOS 的 `SheetPresentationWindow` 有 ~270ms 弹簧，对 `animationBehavior` / `ReduceMotion` 全无反应，故 `settingsPanel(isPresented:content:)`（`Settings/SheetDismissHelper.swift`）在开关开启时改走自建 `NSPanel`（隐藏标题栏、alpha 0.001 背景、`animationBehavior = .none`，**面板内必须铺 `NSVisualEffectView`**，否则深色文字浮在桌面上看不清），关闭时仍用原生 `.sheet`。系统自绘的快捷槽位 `.popover` 与 `NSMenu` 关不掉。详见 `docs/engineering-notes.md` 的「减弱动态效果」。
- **来源应用图标预解析**：`prewarmAppIcons` 在首次快照发布时同步跑一次（22 个来源 ≈ 68ms 主线程，代价全在 `icon(forFile:)` 解码与 36×36 重绘；`urlForApplication` 本身只要 4ms）。**没有负缓存**：未命中时完整查询（扫 117 个运行中应用 + `urlForApplication`）仅 0.32ms，而真库 22 个来源全部能解析、负缓存一次都不会命中——它只对「应用已卸载」生效，却会把结果永久固化，用户重装后仍显示占位符。缓存只管命中，不管未命中。

**引导（`Onboarding/`）**：

- **非激活浮窗**（`canBecomeKey=false`）：取 key 会让弹窗失焦并被自动关闭；首击可达靠 `acceptsFirstMouse`
- **单窗口双形态**：欢迎卡片（居中 380×272）与进度卡片（右下角 320×244）是**同一个窗口**，`beginTour()` 时窗口 frame 补间与内容交叉淡入同时进行（一镜到底）。两个尺寸是显式常量而非 measured —— 形变目标必须提前可知，固定卡片高度也顺带消除了步骤间的高度跳动
- **聚光灯遮罩**（`ignoresMouseEvents=true`）：**必须点击穿透**，否则用户无法操作被高亮的控件。洞 = 目标控件，非整个弹窗
- **步骤推进**：`OnboardingGuide.record(_:)` 由真实操作事件驱动（严格顺序，不匹配则忽略）
- **光斑几何按需上报**：`SpotlightFramePreferenceKey`，仅引导期间挂 GeometryReader；行被 LazyVStack 回收时靠 `hasSelectedRow` + `lastRowRect` 区分「滚出视野」与「未选中」
- **窗口层级**：弹窗 `.floating` → 遮罩 `+1` → 引导卡片 `+2`。预览窗与弹窗同层，故在遮罩之下，需一并纳入光斑

**SwiftUI 关键机制**（详细行为见 `docs/engineering-notes.md`）：

- **弹窗开启**：窗口 alpha 淡入 0.2s easeOut，内容初始缩放 1.04→1.0（`CASpringAnimation` 接近临界无可见过冲，不走 SwiftUI `scaleEffect`）。淡入看门狗：若首帧事务未提交动画被静默丢弃，`show()` 在 0.3s 后校验并 snap 到可见
- **窗口层级不变式**：弹窗与 `.mini` / `.large` 预览窗同为 `.floating` 层；预览必须在 `NSApp.activate` 之后显式 `orderFrontRegardless()`，否则激活会把 key 窗口（弹窗）抬到同层预览之上，预览被主窗口完全遮住（鼠标点击 → 3 秒气泡自动收起 → `Space` 打开新预览时会稳定复现）。onboarding 遮罩在弹窗 `+1` 层，预览低于遮罩，层级不受影响
- **弹窗关闭**：失焦走 `closeWithAnimation()`（`fadeOutDuration = 0.1s` 与 preview `0.15s` 独立并行，0.4s Timer 保证关闭必然执行）；关闭前必须 `makeFirstResponder(nil)`，停止 macOS 15+ 文本插入光标的 120Hz `CADisplayLink`；关闭时置空 `contentView` 和 `popupHostingView`，令整棵 SwiftUI 视图图及图片引用按会话释放。拖拽后自动关闭走直接 `close()`
- **触控板双指滑动与标签页（`FilterMode` 共 6 项：`收藏 / 备注 / 全部 / 图片 / 文本 / 槽位`；默认顺序与显隐均可调，顺序/隐藏集合分别存 `FilterTabOrder` / `FilterTabHiddenTabs`，见 engineering-notes）**：`.scrollWheel` local monitor 在 ScrollView 前拦截，只认手指手势，水平 ≥50pt 且 h:v ≥ 1.5:1；切换请求在下一轮 run loop 合并，快速往返只提交最新状态；**切换 = 先滚到顶、再切 filter**（单一主流程，解决 scrollPosition 与 LazyVStack 行高估算竞速导致的滚动丢失）；**底栏数量用原生 `.contentTransition(.numericText())`（不加 `.drawingGroup()`）+ 启动时 `FontCacheGuard.applyCap()` 压限 `CGFontCache` 至 `64 KB`**——既避免 `drawingGroup` 切 Metal 带来的 +40MB 开窗/动画峰值，又通过压限消除 CoreGraphics 20× 记账偏差导致的 `CGFontStrike` 滞留（详见 engineering-notes）
- **右键上下文菜单**：`PopupHostingView` 发出右键通知，SwiftUI 列表按需读取行 frame；菜单项按稳定 entry_id 重新解析行。图片行含「另存为…」，保存面板期间用 `isPresentingModalPanel` 屏蔽 resign-key 关闭
- **搜索**：统一在 Rust/SQLite 侧完成检索。正文搜索走 SQLite FTS5 trigram 索引（≥3 字符 `MATCH` + 超限行 LIKE 兜底；<3 字符 LIKE 全表扫描；LIKE 回退是有意保留的语义承诺：1-2 字符查询必须命中长文中段）。元数据字段（label、custom_label、source_name）走 LIKE 子串匹配，Swift 侧仅需按 matchIds 筛选并辅以动态日期分组（DayGroup），彻底杜绝前端多字段遍历过滤开销。**图片条目的 `label` 列恒为空**（不落库）：界面上的「Image (W×H)」是读取时由 `width`/`height` 合成的（`types.rs`），因此历史记录**不支持按尺寸搜索图片**，图片只能按 `custom_label`（备注）与 `source_name`（来源应用）命中——这是有意的产品边界，不要对外宣称按尺寸检索。
- FocusState 双管理：isSearchFocused（selectedIndex=0）和 isContainerFocused（selectedIndex>0）。Escape 三层拦截：SwiftUI `.onKeyPress` → PopupHostingView local monitor → Notification。**大预览（`.large`）仍要两步：第一次 Esc 关预览，第二次关主弹窗；只有侧边气泡（`.mini`）时 Esc 一步关闭主弹窗，气泡随弹窗一起消失**；编辑备注或粘贴队列非空时先取消该状态
- **历史列表（0.111.15 起）**：SwiftUI `ScrollView + LazyVStack`，按天使用吸顶 section header，`ItemRowView` 以稳定 entry_id 保留行身份和过渡。拖拽用 `.onDrag` 与 `NSItemProvider`，备注编辑复用行内 `InlineRemarkField`。0.111.4 的原生列表性能记录见 `docs/engineering-notes.md`
- 选中高亮：`matchedGeometryEffect` 驱动圆角高亮在行间滑动；hover 静态填充；删除模式（⌃⌫）高亮变红。**选中填充必须用 `NSColor.selectedContentBackgroundColor`（白字 5.4/6.3:1），不能用 `controlAccentColor`（白字仅 4.07:1，低于 AA）；删除红需向黑混合 22% 才够 5:1。选中行不画来源胶囊**——浅色主题的 `popupTagBackground` 是近白块，压在蓝底上很跳

### 数据隔离与签名细节

**必须用正式签名身份构建**：ad-hoc 签名的 cdhash 每次构建都变，会影响 TCC/辅助功能授权稳定性与分发校验。`build.sh` 自动用 `security find-identity -v -p codesigning` 并按 **`Developer ID Application|Apple Development` 过滤**取第一个匹配身份（与 CI 同一套规则；过滤是必要的——不再"取第一个 codesigning 身份"，否则会静默选中无关的自签名/他人证书），找不到可用身份时仅可新建或替换 ad-hoc 产物，已有正式签名包会保留。构建在临时目录完成签名验证后原子替换旧包。构建结束会回显 `codesign -dv` 的 `Authority`/`Signature` 行供确认。

### 测试数据隔离与单实例守卫

- **数据隔离统一走 `COPYATTACH_DATA_DIR`**（`src/db/schema.rs` `get_persist_dir` 优先读取该环境变量，未设置才回退 `$HOME/Library/Application Support/CopyAttach`；仅 `src/stress/inject.rs` 默认路径仍读取 `HOME`）。压测脚本 `scripts/stress/` 与真实路径测试 `src/tests/soft_delete_real.rs` 均用 `COPYATTACH_DATA_DIR=/tmp/...` 隔离数据库，无需覆盖 `HOME`。
- **环境变量一览**：`COPYATTACH_DATA_DIR`（数据目录覆盖）、`COPYATTACH_PERF`（启用 `__CA_PERF__` 性能埋点）、`COPYATTACH_SUPPORT_DIR`（`videos/demo.sh` 隔离演示库换位路径）。
- **初始化 FFI** 为 `clipboard_init_with_threshold_and_favorites`（`src/ffi/init.rs`，不存在 `clipboard_init`）。
- **单实例守卫**：启动第二个 GUI 实例会被直接 `exit(0)` 并激活已有实例（日志出现 `Another CopyAttach instance … is running`），测试隔离实例前需先退出已有进程或只跑 Rust 测试二进制。

### 捕获读取竞态（0.115.2，2026-12-26）

- `data_suite.sh` 的 50 条节奏捕获（0.7s 间隔）在 `npcua` 副会话里稳定偶发漏条（45–49/50）。诊断埋点证实丢失的那条都出现了 `diag.observed` 后 1ms 内 `diag.notext`：`pbcopy` 分步写入剪贴板，changeCount 先增加、字符串数据尚未就绪，`arboard::get_text()` 返回 `ContentNotAvailable`，旧实现直接丢弃已观察到的变化且不回滚 changeCount，条目永久漏记。
- 修复：文本读取为空时原地短重试（3 × 10ms）后再判定空；`pending_final` 期间保持 15ms 快速轮询直到 quiet 到期（`test_pending_final_keeps_fast_poll_until_quiet`）。`data_suite.sh` 连续 3 轮 50/50 通过（修复前 4 轮失败率 100%）。

### PNG 编码输出预分配（0.115.2，2026-12-26）

- CI `cargo test` 在 `test_streaming_hash_and_thumbnail_match_full_decode` 偶发失败：回溯帧 6/7/8 指向测试闭包，与 `Option::unwrap()` 在测试体返回 None 的帧序一致 —— `encode_png` 或 `create_thumbnail_fast` 的 `claim_pages` 被拒。实测各用例 PNG 输出总比原始 RGBA 大（+91…+3613 字节），`encode_png_into` 却只按 `rgba_bytes.len()` 预分配，`write_to` 每次都会触发 Vec 倍增 realloc，违反「大缓冲禁止 realloc 增长」契约：在 macOS 26 CI 上生成多 vm_map entry 块，后续 `claim_pages` 报 EINVAL 返回 None（Phase 2 编码失败还会移除待落库图片条目）。
- 修复：`png_encode_capacity` 按 `raw + height + raw/1024 + 1024` 预留上界，编码后若仍增长则换入新的已认领缓冲；新增 `test_encode_png_into_reserves_room_for_png_overhead` 断言容量等于上界且缓冲指针不移动。

### 新分配缓冲认领被拒（0.115.2，2026-12-27）

- 更正上一节：预分配没有消除 CI 失败。预分配之后的运行 51977333110 记录到 `madvise FREE_REUSE failed len=8290304: Invalid argument`，紧接着 `encode scratch cap=8304604 could not be claimed`，即刚 `Vec::with_capacity` 出来、尚未写入的缓冲被拒。「首次分配永远是单一映射、认领必成功」不成立。
- 只在 CI 的 `macos-26-arm64` 镜像上观察到；本机 macOS 27.3 跑测试二进制 120 轮（全量 80、图片 40）0 次。内核拒绝的具体原因未确认。
- 处理：新缓冲统一走 `alloc_claimed` / `alloc_claimed_zeroed`，被拒的块先持有再另行分配，避免 malloc 把同一块还回来，最多 4 次，仍失败才返回 None。同一次失败运行里其他同尺寸分配认领成功，这是重试的依据；在 macOS 26 上的效果待 CI 复验。

### UI 套件预览场景的按键时序（0.116.1-dev，2026-12-27）

- 单独以 `COPYATTACH_VERIFY_SCENARIO=preview` 运行 `ui_suite.sh` 时，`open-popup` 一旦发现窗口就立即发送 `Space`，弹窗尚未成为 key window，8/8 轮全部丢失（报告为「Space 未打开预览」）。窗口出现后延迟实测：0.0s 0/3、0.1s 3/3、0.2s 3/3、0.5s 3/3；`preview` 场景在 `press space` 前加 0.2s 等待后通过。此前收据跑的是默认 `scenario=all`，预览前已有收藏/删除步骤的等待，未暴露该竞态。
