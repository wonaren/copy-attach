<p align="center">
  <img src="assets/icon_inner.svg" alt="CopyAttach" width="96">
</p>

<h1 align="center">CopyAttach</h1>

<p align="center">
  <strong>做全网最轻量高效的 macOS 剪贴板管理器。</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13.3%2B-000000?style=flat&logo=apple&logoColor=white" alt="macOS 13.3+ (Apple Silicon &amp; Intel)">
  <img src="https://img.shields.io/badge/Swift-6%2B-f05138?style=flat&logo=swift&logoColor=white" alt="Swift 6+">
  <img src="https://img.shields.io/badge/Rust-1.75%2B-dea584?style=flat&logo=rust&logoColor=white" alt="Rust 1.75+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPLv3-3da639?style=flat" alt="License GPLv3"></a>
</p>

---

<p align="center">
  <a href="https://copyattach.abovepast.shop/"><img src="assets/icon_inner.svg" alt="CopyAttach" height="14" style="vertical-align: -1px;"> 官方网站 copyattach.abovepast.shop</a>
</p>

CopyAttach 是一款专为 macOS 设计的极轻量、高效、自由开源剪贴板管理器。它在后台默默记录你复制的一切——文本、代码、链接、图片，通过全局快捷键让你在任何应用中极速检索、预览与盲打粘贴。

自 **v0.108.0** 起，CopyAttach 全面转为**完全免费与开源**，代码遵循 **GNU General Public License v3.0 (GPLv3)**。从渲染帧率到磁盘写入，从原子内存回收（madvise）到功耗治理，每个环节都经过严苛打磨，坚守**纯本地离线、零数据上传、零后台遥测**的极客精神。

支持 **macOS 13.3+ (Apple Silicon & Intel)**。手动下载时，Apple 芯片选文件名含 `arm64` 的安装包，Intel 芯片选 `x86_64`。应用内更新会自动选择匹配的版本。

## 安装 <img src="https://cdn.simpleicons.org/homebrew/FBB040" height="24" alt="Homebrew">

<p align="center">
  <a href="https://brew.sh"><img src="https://img.shields.io/badge/Homebrew-%E4%B8%80%E8%A1%8C%E5%AE%89%E8%A3%85-FBB040?style=for-the-badge&logo=homebrew&logoColor=white" alt="通过 Homebrew 一键安装"></a>
  &nbsp;
  <a href="https://github.com/wonaren/copy-attach/releases/latest"><img src="https://img.shields.io/badge/GitHub-%E4%B8%8B%E8%BD%BD_DMG-181717?style=for-the-badge&logo=github&logoColor=white" alt="从 GitHub Releases 下载 DMG"></a>
  &nbsp;
  <a href="https://dl.abovepast.shop/lanzou"><img src="https://img.shields.io/badge/%E8%93%9D%E5%A5%8F%E4%BA%91-%E9%93%BE%E6%8E%A5%28%E6%8F%90%E5%8F%96%E7%A0%811234%29-1E90FF?style=for-the-badge&logo=data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCI%2BPHBhdGggZmlsbD0iI2ZmZiIgZD0iTTE5LjM1IDEwLjA0QzE4LjY3IDYuNTkgMTUuNjQgNCAxMiA0IDkuMTEgNCA2LjYgNS42NCA1LjM1IDguMDQgMi4zNCA4LjM2IDAgMTAuOTEgMCAxNGMwIDMuMzEgMi42OSA2IDYgNmgxM2MyLjc2IDAgNS0yLjI0IDUtNSAwLTIuNjQtMi4wNS00Ljc4LTQuNjUtNC45NnoiLz48L3N2Zz4=&logoColor=white" alt="蓝奏云 链接（提取码 1234）"></a>
</p>

```bash
brew install --cask wonaren/tap/copyattach
```

## 特性


- **临时置顶与自由拖动** — 点击弹窗右上角图钉可临时置顶，切换应用或连续点贴不再自动收起（关闭后自动取消）；按住顶栏或底栏空白处即可自由拖动窗口位置。
- **标签、备注与收藏文本** — 给任意条目贴彩色标签，在「收藏」页按标签筛选，或直接搜标签名（支持 `#标签名`）；随时添加自定义备注（⌥R），也能在收藏页直接新建常用文本、编辑已有文本条目的内容与标签。
- **全局快捷槽位** — 弹窗内按住**右 ⌘** 弹出九宫格拨盘，右 ⌘+1~9 把条目绑定到固定槽位；之后在任何应用中按右 ⌘+数字即可直接粘贴，无需唤出弹窗。
- **粘贴队列，逐项取用** — 列表内按 `⌘C` 连续标记多项入队（自动按序标号 ① ② ③），按回车确认后前往目标应用，直接按系统原生的 `⌘V` 即可按顺序逐项粘贴（⇧⌘V 跳过当前，Esc×2 退出），配合屏幕顶部轻量悬浮胶囊 HUD，大幅减少窗口频繁切换。
- **批量拖拽，一次落位** — 队列中的任意一条都能整组拖出：拖到目标应用（可见窗口即可，未激活时会先切过去）松手，组内条目按标记顺序自动依次发送，顶部胶囊显示进度；中断后剩余项保留，可再次拖拽或回车重试。
- **撤销删除** — ⌃⌫ 快速删除，⌘Z 撤销恢复；删除只在数据库侧表标记一行、载荷原地不动，内存与磁盘零额外占用。撤销深度可在「1 条 / 16MB / 64MB / 256MB / 不限制」间调整（默认 1 条，7 天保留期）。
- **智能隐私与忽略规则** — 支持按应用 bundle ID、内容类型或短文本过滤，自动拦截 1Password 等密码管理器内容，纯本地离线运行；数据导出备份在后台进行，不阻塞界面。
- **钉图** — 选中图片按 **⌘P** 钉在屏幕上随时查看：可拖动、捏合缩放、拖到屏幕边缘收成细条（光标靠近自动展开），按住晃几下还能拖进其他应用，双击关闭。

## 快捷键

| 操作 | 快捷键 | 效果 |
|---|---|---|
| **唤出 / 隐藏** | **⌥Space** | 一键唤出或隐藏历史弹窗（可在设置中自定义录制） |
| **导航选择** | **↑  /  ↓** | 选择上 / 下一条记录（侧边同步浮出小预览） |
| **立即粘贴** | **⏎** | 粘贴选中条目至当前活跃应用并自动收起（若已入队则启动顺序粘贴） |
| **标记入队 / 移出** | **⌘C** | 历史列表内按 ⌘C 标记入队序号 ① ② ③，再次按下取消标记 |
| **队列取用** | **⌘V / ⇧⌘V / Esc×2** | 队列启动后：⌘V 顺序粘贴、⇧⌘V 跳过当前、连按两次 Esc 退出 |
| **完整预览** | **Space** | 预览完整内容（文本等宽排版 / 大图捏合缩放） |
| **钉在屏幕上** | **⌘P** | 把选中图片钉在屏幕上（拖动 / 缩放 / 贴边 / 双击关闭） |
| **收藏切换** | **⌥P** | 收藏 / 取消收藏当前选中条目 |
| **添加备注** | **⌥R** | 为当前条目添加或修改自定义备注 |
| **快速删除** | **⌃⌫** | 删除选中条目（软删除，可 ⌘Z 撤销） |
| **撤销删除** | **⌘Z** | 撤销上一步删除操作，原位置恢复 |
| **序号直达** | **左 ⌘ + 1 ~ 9** | 直接粘贴当前列表第 1 ~ 9 项 |
| **槽位拨盘** | **右 ⌘（按住）** | 弹出九宫格拨盘查看槽位绑定 |
| **绑定 / 解绑槽位** | **右 ⌘ + 1 ~ 9** | 把选中条目绑定到槽位，再次按下解绑 |
| **全局槽位粘贴** | **右 ⌘ + 数字** | 弹窗关闭时，在任意应用中直接粘贴已绑定槽位的内容 |
| **偏好设置** | **⌘,** | 打开偏好设置（平滑让出焦点直达设置） |
| **切换分类** | **← / →** | 切换过滤标签页（收藏 / 备注 / 全部 / 图片 / 文本 / 槽位） |
| **调整标签** | **拖动 / 右键** | 拖动标签换位，右键可左移、右移、隐藏或恢复标签 |
| **右键菜单** | **右键** | 上下文菜单（插入 / 预览 / 钉图 / 复制 / 另存为 / 收藏 / 备注 / 编辑内容 / 标签 / 快捷槽位 / 删除） |
| **退出 / 取消** | **Esc** | 关闭弹窗或退出预览（大预览需按两次：先关预览再关弹窗） |

*注：在触控板上双指左右轻扫亦可流畅切换过滤标签页；直接键入字母数字即聚焦搜索框（支持 `#标签名` 按标签检索）；按住顶栏或底栏空白处可拖动弹窗，点右上角图钉可临时置顶。*

## 技术栈与架构

- **Rust 后端**（`src/`，编译为 cdylib `libcopy_attach.dylib`）— 剪贴板底层监控、去重、图片解码与缩略图、SQLite FTS5 持久化与分配器级内存回收（`madvise`），通过 80 个 C FFI 接口导出。
- **Swift 6 前端**（`SwiftApp/`，LSUIElement agent app）— Swift 6 严格并发架构（`@MainActor` 隔离 + `ObservableObject` 状态管理，兼容 macOS 13.3+），AppKit / SwiftUI 无边框原生浮动面板，ProMotion 120fps 滑动与后台缩略图预热。

## 无负担的设计

作为长期常驻后台的系统级工具，我们对每一毫秒、每一 KB 都斤斤计较：

| 维度 | 设计实践 | 实测表现 |
|---|---|---|
| **性能流畅** | 紧凑快照 + 两阶段图片捕获 + 缩略图后台预热 + 惰性行格式化 + 后台导出备份 | 10,000 条满压下复制到列表就绪 **1.2 ms**、方向键 6.6 ms 上屏、捕获到 UI 察觉 0.18 ms |
| **内存克制** | 全文移出内存 + 4MB SQLite page cache + 8MB 缩略图缓存 + 预览直解进 IOSurface + SQLite/图片 `madvise` 严格回收 + `CGFontCache` 有界缓存治理 | 10,000 条（553 MB）库空闲实占 **24 MB** 量级；v0.116.1 实测开窗图形峰值再降约 **40 MB**（300 条库开窗 40.5 MB、连续 20 次计数更新稳态 43–44 MB，保留原版数字动画） |
| **存储精简** | 全文走 SQLite FTS5 trigram 索引 + write-through 单事务落盘 + 即时去重与平滑淘汰 | 数据库严格受控于可调阈值，零无界增长 |
| **功耗节制** | changeCount 轻量检测 + Rust 条件变量事件驱动 + Phase 2 有界背压异步编码 | 15 次 1 秒采样空闲 CPU 全部 0.0% |
| **交互高效** | ⌥Space 一键唤出 + CJK 感知全文搜索 + 关键词实时高亮 + 键盘盲打粘贴 | 按下 ⌥Space 到内容挂载 p50 ~31–34 ms；菜单到发出 ⌘V p50 3.5 ms |

## 压力测试与性能

以下数据为 **v0.115.1-dev 实机复测**（Apple M5 / macOS 27.2.1 / 10 核 / 16 GB，固定随机种子 `42`），全部由 `perf/analyze.py` 的 9 条门禁校验通过后采信（本轮 self-check verdict `swift15_rust7_seen11_clk1_skew35us`，时钟偏差 35 µs）。复现路径：`STRESS=1 ./build.sh` 编译带埋点的构建，`stress_gen` 生成数据，`COPYATTACH_DATA_DIR` 隔离实例 + CGEvent 注入真实按键驱动交互，`perf/analyze.py` 按 pid + 墙钟窗口切分相位后统计。

### 冷启动与唤出（10,000 条 / 553 MB 库，各 5 次取中位数）

| 阶段 | 实测值 | 说明 |
|---|---|---|
| 进程启动 → 后端就绪（自检 verdict 落盘） | **232 – 238 ms** | 载入水位、按需元数据、不触全文；3,000 条库同为 238–243 ms |
| 唤出 → 内容挂载 (`open->content_appear`) | **p50 34 ms / p95 77 ms** | 3,000 条库为 p50 31 ms；较 v0.108 的 43–55 ms 进一步缩短 |
| 关闭弹窗 (`popup.close`) | **p50 6.2 ms / p95 10.1 ms** | 收起动画不阻塞列表释放 |

### 事件驱动交互流水线实测

10,000 条满压库，弹窗打开状态下的真实按键驱动（每个相位单独切窗统计）：

| 关键链路 / 操作 | 3,000 条 | 10,000 条 | 机制与说明 |
|---|---|---|---|
| **捕获 → UI 感知** (`capture->ui_observed`) | p50 0.17 ms / p95 0.23 ms | **p50 0.18 ms / p95 0.27 ms** | Rust condvar 即时唤醒 |
| **SQLite 单事务写穿** (`db.write`) | p50 1.0 ms | **p50 0.98 ms** | insert + dedup + trim 单事务 WAL |
| **Rust 快照序列化** (`snapshot.pack`) | p50 0.17 ms | **p50 0.19 ms** | ~300 KB 打包 |
| **Swift 快照解码** (`snapshot.decode`) | p50 24.3 ms¹ | **p50 0.53 ms** | 行展示字符串改为惰性计算后，解码只剩 String 构造（0.3 ms） |
| **列表重载发布** (`popup.reload`) | p50 35.4 ms¹ | **p50 1.0 ms** | 「复制后整表刷新」的真实成本 |
| **捕获 → 列表就绪** (`capture->list_published`) | p50 45.1 ms¹ | **p50 1.2 ms / p95 1.7 ms** | 端到端整表更新，较 v0.108 的 103.7 ms 快约 86 倍 |
| **方向键 → 选中态上屏** | p50 13.5 ms | **p50 6.6 ms / p95 8.9 ms** | 键盘导航不触碰快照 |
| **缩略图解码** (`thumb.decode_total`) | p50 18.1 ms | **p50 16.2 ms / p95 28.1 ms** | 缓存未命中路径；命中时零解码。较 v0.108 的 3.6 ms 有回退（ImageIO 0.7 ms + 读 blob 0.09 ms，其余在调度与解码管线），列入待优化 |
| **预览窗口建立** (`preview.open`) | p50 5.2 ms | **p50 4.9 ms / p95 11.1 ms** | 预览直解进 IOSurface，不再经 CGImage 额外复制 |
| **菜单 → 发出 ⌘V** (`paste.menu_to_keystroke`) | — | **p50 3.5 ms** | 含两阶段写剪贴板与关闭弹窗 |
| **撤销删除** (`undo.perform`) | — | **p50 2.0 ms / p95 14.1 ms** | 主线程同步 DB 读 + 回插 |

> ¹ 3,000 条库的「快照解码 / 列表重载 / 捕获→列表就绪」数字反而高于 10,000 条库，是因为该行是**首屏全量解码**的口径（弹窗冷打开后第一次整表刷新）；10,000 条库的数字取自增量捕获链路（新条目入列触发的重载）。两者口径不同，不可横向比较——惰性格式化后，增量重载已经不随行数增长。

> ✅ **v0.108 时期最大待优化点已消除**：当时「列表重载 103 ms、98% 成本在 Swift 侧 `formatDisplayPreview`」；0.111.15 起行展示字符串改为惰性/增量计算后，`format_preview` 在增量重载中只占 **38 µs**，整表重载降到 1 ms 量级。

### 内存基线

> 💡 **内存测量标准**：以 `vmmap -summary` 的 `Writable regions` 为准（`resident` = 真实物理内存，`written` = 脏页账本），并同时记录 `Physical footprint`。关闭埋点后测量（埋点本身每 span 写一行日志会抬高占用与 CPU）。

| 运行场景 | 物理内存 `footprint` | `resident` | `written` | 机制说明 |
|---|---|---|---|---|
| **干净冷启动空闲（10,000 条库）** | **28.2 MB** | 23.3 MB | 23.1 MB | 启动不扫剪贴板，元数据按需加载 |
| **干净冷启动空闲（3,000 条库）** | **25.5 MB** | 21.0 MB | 20.8 MB | 与库体积弱相关 |
| **弹窗稳态（10,000 条）** | **58.3 – 59.3 MB** | 61 – 66 MB | 54 – 60 MB | SwiftUI 视图图 + CoreText 字形缓存 + 8 MB 缩略图缓存 |
| **关闭弹窗后（12 轮开关）** | **59.1 – 59.8 MB**（3,000 条库 56.4 MB） | 67 – 72 MB | 59 – 65 MB | footprint 与稳态持平、零累积；`written` 高出的部分落在已标记可回收的内存分区，不计入 footprint |
| **浏览 3 张大图预览后关闭**（10,000 条库） | **62.4 MB** | 53.0 MB | 45.6 MB | 预览直解进 IOSurface；较 v0.108 同场景（72.4 MB、且比操作前高 21 MB 不回落）明显改善 |
| **撤销删除（⌘Z）栈开销** | 0 MB（零钉住） | — | — | 删除只写侧表一行，载荷行不动；撤销读回一条即释放 |
| **空闲 CPU** | **0.0%**（15 次 1 s 采样全部为 0） | — | — | changeCount 轻量检测 + 事件驱动 |

### 全文与元数据搜索实测（10,000 条库，6,000 条文本）

`clipboard_search_ids` 一次调用会跑三条 SQL（FTS5 + 超长文本兜底 LIKE + 元数据 LIKE），下面按 SQL 层与端到端两层分别给出：

| 层次 | 实测耗时（p50） | 说明 |
|---|---|---|
| **Rust `search.query`（FTS 命中）** | **55.3 ms**（`lorem` 命中 973 行） | FTS5 trigram + 兜底 LIKE + 元数据 LIKE 三路合计；命中面宽时的最坏情况 |
| **Rust `search.query`（LIKE 路径）** | **48.8 ms** | 1 万行扫描 |
| **Swift 端到端（ASCII，含 debounce）** | **150.6 ms** | 去抖 80 ms + 查询 + 过滤上屏 |
| **Swift 端到端（CJK，含 debounce）** | **239.8 ms** | 去抖 150 ms，差值 ≈ 两档 debounce 之差 |
| **Swift 过滤上屏** (`search.filter`) | **63.2 ms** | 结果集排序与发布的成本 |

## 构建与运行

### 环境要求
- **macOS 13.3+ (Apple Silicon & Intel)**
- **Xcode 16+**（含 macOS SDK 15.0+）
- **Rust 1.75+**

### 一键构建
```bash
# 完整构建（Rust release + Swift 应用编译 + 证书签名）
./build.sh

# 编译带压力测试面板的版本
STRESS=1 ./build.sh

# 仅编译 Rust 动态库
cargo build --release

# 运行单元测试
cargo test
```

默认构建当前架构。用以下命令生成两份独立的 DMG，每次打包读取根目录 `CopyAttach.app` 的实际架构。Apple 芯片上按此顺序构建，最后保留原生版本。

```bash
rustup target add x86_64-apple-darwin aarch64-apple-darwin
ARCH=x86_64 ./build.sh && build/package_dmg.sh
ARCH=arm64 ./build.sh && build/package_dmg.sh
```

DMG 位于 `build/`。退出已有实例后，执行 `open "CopyAttach.app"` 启动最后构建的版本。

## 免费与开源

CopyAttach 自 **v0.108.0** 起全面免费与开源。所有功能无需激活码、无需联网验证、永久离线可用。源代码、发布产物与更新下载均在 [wonaren/copy-attach](https://github.com/wonaren/copy-attach) 仓库。

## 许可证

本项目遵循 [GNU General Public License v3.0](LICENSE) (GPL-3.0) 自由软件协议。

商业历史版本（<= v0.107.10）及相关许可证架构已归档封存于 `archive/commercial-v0.107` 分支。
