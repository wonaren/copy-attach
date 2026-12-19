# 钉图重设计方案（指针优先版）

> 状态：设计记录（历史）。与当前实现冲突的部分以代码为准；捏合缩放已在后续版本重新加入（`PinWindow.swift` + `PinPinchEventTap.swift`），`reversals` / `fadeOutForDrag` 仍在使用。改钉图前查 `docs/feature-map.md`。

保留你认可的四点：⌘P 触发、钉图像窗口一样用、主动收边但保留小耳朵、统一可打断的弹簧动画。
上一版把「像窗口一样」理解成键盘焦点，评审确认这条路在 LSUIElement agent app 里是有害的，本版改为指针语义，理由见 §2.1。

---

## 1. 与上一版的差异

| 项 | 上一版 | 本版 | 原因 |
|---|---|---|---|
| 「像普通窗口」 | 可成为 key，Esc/⌘W/⌘C | 指针语义；键盘不参与 | 见 §2.1 |
| 捏合缩放 | 主路径 | 删除，只保留滚动缩放（后续版本已重新加入：`PinWindow.swift` + `PinPinchEventTap.swift`） | 非激活面板收不到 `magnify`（当时判断） |
| 拖出 | 右键菜单项发起拖拽 | ⌥+拖动（必须由真实 mouseDown 发起） | `beginDraggingSession` 需要活的拖拽事件 |
| 钉图文件 | `$TMPDIR/CopyAttach/Pin`，关闭即删 | `~/Library/Caches/CopyAttach/Pin`，复制/拖出另生成临时文件 | TMPDIR 会被系统清；把会被删的文件交给剪贴板 = 之后粘贴丢文件 |
| 从大预览钉住 | 先 `closePreview()` 再异步解码 | 直接交出已解码的 surface 与图片区 rect | 现在的顺序会先销毁预览，且 `.large` 没有 `onImageLoaded` |
| 耳朵几何 | 14×48pt 标签 | 保留现有 16pt 宽、满高的竖条 | 你已经做好且认可；改成 48pt 标签要重写贴边数学 |
| peek 驱动 | 只用 TrackingArea | TrackingArea（出现）+ 120ms Timer（隐藏） | 窗口在静止光标下移动不会产生 enter/exit |
| 滚动 | 普通滚动缩放 + 双指横滑贴边 | 滚动即缩放，删除横滑贴边 | 横滑是隐藏手势，且与缩放抢同一批事件 |
| 从列表行飞出 | 行缩略图 rect → 落点 | 弹窗中心 → 落点 | 行 rect 的偏好只有右键菜单/键盘预览时才发，⌘P 拿不到 |

---

## 2. 核心决策

### 2.1 「像普通窗口」= 指针语义，不给键盘焦点

钉图是 `[.borderless, .nonactivatingPanel]` + `canBecomeKey=false`。改成能拿 key 之后，它会在 CopyAttach 没有激活的情况下静默吞掉用户的按键——编辑器看起来还是前台，打字却没有反应。弹窗能这么做是因为它一失焦就关，钉图会一直活着。

所以：

- **像窗口的部分**：拖动 1:1 跟随、松手夹回屏幕、缩放、双击调大小、点击置顶、右键菜单、悬停 × 关闭。
- **不做的部分**：Esc / ⌘W / ⌘C / ⌘0 一律不绑。关闭走 × 和右键，复制走右键，另存走右键。
- **Esc 必须放行**：钉图永不拦截 Esc，用户按 Esc 是给前台应用的。

> 可选（默认不做）：点击后进入焦点态，画 1px 焦点环，Esc/⌘W/⌘C 生效，点窗口外自动 resign。代价是多一条全局鼠标监听 + 焦点可能被用户忘记。评审三份一致建议不做，先不做。

### 2.2 收边是显式动作，不是拖到边缘的副作用

拖动全程 1:1，不缩、不吸附。只有「松手时窗口边缘距外侧边 ≤4pt」或「松手点距外侧边 ≤24pt」才收边。靠近到 120pt 时屏幕边缘浮出一条高亮，告诉用户这里可以放。内侧共享边（两块屏相接那条）永不收边。

### 2.3 一个弹簧，按过渡调参数

`NSView.displayLink`（macOS 14+，项目最低 15）驱动，每帧读当前 frame 与速度再积分。新目标到来从当前值和当前速度继续，所以任何时刻都能打断。参数见 §6。

### 2.4 钉住时落一份 PNG，但绝不把它交给剪贴板

- 落盘位置 `~/Library/Caches/CopyAttach/Pin/<entryId>.png`，后台队列写，不阻塞出现动画。
- 用途只有两个：100% 视图重新解码、复制/拖出时的源。
- 复制和拖出**另生成** `$TMPDIR/CopyAttach/Drag/…`（已有 60s TTL 清理），钉图自己的文件不参与，关闭时删掉。
- 写盘完成前右键菜单的「复制图片 / 拖出」置灰，避免竞态。

---

## 3. 状态与几何

两个常驻状态，peek 是贴边态的表现形式。

```
        ⌘P / 右键 / 大预览底栏
 (无) ───────────────────────► 浮动 ──────────────┐
                                │ ▲               │ 松手距外侧边 ≤4pt
   悬停 300ms 出现 ×             │ │ 点击耳朵      │ 或松手点距外侧边 ≤24pt
   右键「收边」                  ▼ │               ▼
                               贴边 ──悬停 150ms──► peek
                                ▲ │◄──离开 300ms───┘
                                └─ 向内拖 >40pt（跟随光标，弹簧放大）
   任意态 ── × / 右键关闭 / 右键关闭全部 ──► (无)
```

**浮动**

- 出生尺寸：按源像素等比 fit 进 `visibleFrame` 的 40%，短边最小 120pt。
- 出生位置：从大预览钉住 = 预览图片区 rect；从列表/右键/⌘P = 弹窗中心。两者都先夹回 `visibleFrame`。
- 可缩放范围：短边 40pt ~ 屏幕宽 ×3；缩放时夹住 frame，保证至少 40pt 在屏内。
- 层：`.floating`；`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`，跟着用户走，包括全屏应用。

**贴边（耳朵）**

- 窗口 frame **不变**，整体平移到屏幕外，只留 `earWidth = 16pt` 的竖条。可见高度 = 缩略图高度。
- x 以 `visibleFrame` 为准：右 = `visibleFrame.maxX - 16`，左 = `visibleFrame.minX - W + 16`。
- 同一屏同一边的耳朵纵向排成一条轨，轨顶锚定第一张钉图原来的中心 y；超出可用高度时整体压缩，单耳最低 24pt；压到下限仍放不下就拒绝收边并 toast。
- 耳朵上画一条 2pt 的握把（`theme.popupRowBorder` 色），区分于背景。

**peek**

- 窗口尺寸不变，纯平移：右 = `visibleFrame.maxX - W`，左 = `visibleFrame.minX`，右/左边缘贴死屏幕边。
- 目的只是认出是哪张，不放大、不恢复原尺寸。

**几何修正（相对现状）**

- 所有边缘判定改用 `visibleFrame`（现在用 `screen.frame`，耳朵会被 Dock 盖住、轨顶会顶到菜单栏）。
- 外侧边判定：没有另一块屏的对边在 1pt 内且垂直区间重叠。
- 监听 `NSApplication.didChangeScreenParametersNotification`：清空 `PinDock` 字典（现在按 `CGDirectDisplayID` 缓存 `NSScreen`，永不失效），按 displayID 重新解析屏幕，贴边的钉图迁到同侧外侧边，浮动的夹回屏幕。

---

## 4. 交互映射表

| 操作 | 浮动态 | 贴边态 |
|---|---|---|
| 拖动 | 1:1 跟随，不缩放；松手夹回 `visibleFrame` | 沿边上下拖动，调整耳朵顺序 |
| 拖到外侧边 | 距边 120pt 起边缘高亮；松手 ≤4pt 或光标 ≤24pt 则收边 | — |
| 向内拖耳朵 >40pt | — | 弹簧放大到 `restoreFrame` 尺寸，锚在光标，落定后交给 1:1 拖动 |
| 单击（无移动，阈值 6pt / 80ms） | 置顶（`orderFrontRegardless`） | 展开回 `restoreFrame` |
| 双击 | 适应尺寸 ↔ 100% 切换，以光标为锚 | 等同单击 |
| 悬停 300ms | 右上角淡入 ×（唯一常驻外框元素） | 150ms 后 peek；移开 300ms 收回 |
| ⌥ + 拖动 | 立即开始拖出文件（`NSDraggingSession`），钉图留在原处 | 不可用 |
| 滚动 | 以光标为锚缩放（含水平分量按主导轴） | 不可用 |
| 捏合 | 以光标为锚缩放（后续版本已重新加入，见文首状态） | 以光标为锚缩放（后续版本已重新加入，见文首状态） |
| 右键 | 复制图片 / 另存为… / 拖出（按住 ⌥ 拖动）/ 适应尺寸 / 实际大小 / 收到边缘 →/← / 关闭 / 关闭全部钉图 | 展开 / 复制图片 / 关闭 / 关闭全部钉图 |

**阈值与冲突处理**

- 耳朵上点击 vs 拖动的判定阈值从 3pt 提到 6pt，并要求按住 ≥80ms，否则 16pt 宽的目标几乎拖不动。
- 任何钉图的鼠标键按下期间，所有 peek 暂停（避免拖耳朵时邻居弹出来）。
- × 是真实子视图，`hitTest` 在 `mouseDown` 之前判掉，否则会变成拖动。
- 拖动开始（`mouseDown`）时取消正在跑的弹簧并 snap 到当前显示位置，速度归零；松手时用最后 80ms 的指针位移给弹簧播种初速度。

---

## 5. 触发

- **⌘P**：加在 `PopupHostingView.performKeyEquivalent` 的可编辑文本守卫**之前**（`PopupHostingView.swift:308` 之前，紧挨快捷槽位分支），精确匹配 `.command`，排除 option/control/shift。文本行静默忽略。
  - 不能加在守卫之后：搜索框和行内备注都是可编辑 `NSTextView`，守卫之后的分支永远走不到。
  - 大预览打开时钉预览里的那张，不是 `selectedIndex` 指向的那张（右键菜单可以直接预览非选中行）。
- **右键菜单「钉在屏幕上」**：已有，保留，标注 ⌘P。
- **大预览底栏「钉住」按钮**：只在 `item.isImage && onPin != nil` 时出现。底栏同时用于大文本，不能无条件加。要把 `onPin` 从 `PreviewWindow.init` 穿过 `makeContent` → `PreviewContent` → `PreviewFooterBar`，并重算 `PreviewFooterBar.minimumWidth`（它喂给 `contentSize`）。
- **删除双击空格**：`HistoryPopupContent.swift:448-457` 的 `lastSpaceAt` 与 `pinSelectedImage()` 一起删，空格只负责预览。
- **去重**：按 `entry_id` 建索引（`PinWindow` 要暴露 `entryId`，现在 item 藏在 `PinView` 私有属性里）。已钉过 → 置顶 + 一次 0.97→1 的缩放脉冲；若它是贴边态 → 先展开再脉冲。`destroy()` 一开始就从索引移除，否则淡出期间会被去重命中。
- **钉住后关闭弹窗**：捕获弹窗的会话代际，`await` 之后只在同一会话时才关，否则会关掉用户重新打开的弹窗。

---

## 6. 动画规格

统一弹簧 `FrameSpring`，damping 0.90（过冲 <0.2%），response 按过渡取值。

| 过渡 | 类型 | response | 起点 → 终点 | 可打断 | 减弱动态 |
|---|---|---|---|---|---|
| 从大预览钉住 | 无动画（交接） | — | 预览图片区 rect，同 surface、同 alpha、无阴影 → 弹簧到 40% 落点 | 是 | 直接到落点 |
| 从列表/⌘P 钉住 | 弹簧 + 0.94→1 缩放 | 0.26 | 弹窗中心 → 落点；弹窗同时 0.15s 淡出 | 是 | 直接到落点 |
| 去重脉冲 | layer 缩放 | — | 1 → 0.97 → 1，0.20s easeInOut | 否 | 只置顶 |
| 关闭 | 淡出 + 内收 2% | 0.16 | 当前 frame | 否 | 立即 remove |
| 拖动 | 无动画 | — | 1:1 `setFrame` | — | 相同 |
| 松手夹回 | 弹簧 | 0.26 | 松手 frame → 夹回 frame | 是 | 直接 setFrame |
| 双击 / 菜单改尺寸 | 弹簧 | 0.26 | 当前 → 目标，以光标为锚 | 是 | 直接 setFrame |
| 滚动缩放 | 无动画 | — | 逐事件 | — | 相同 |
| 收边 | 弹簧 | 0.30 | 浮动 frame → 耳朵 frame（同时平移 + 缩窄） | 是 | 直接到耳朵 |
| 展开 | 弹簧 | 0.26 | 耳朵 → `restoreFrame` | 是 | 直接 setFrame |
| peek 伸出 | 弹簧 | 0.18 | 耳朵 → peek（纯平移） | 是 | 直接切换 |
| peek 收回 | 弹簧 | 0.18 | peek → 耳朵 | 是 | 直接切换 |
| 轨重排 | 弹簧（每耳独立） | 0.24 | 旧 → 新 | 是 | 直接 setFrame |
| × 显示/隐藏 | 淡入淡出 | — | alpha 0↔1，0.12s easeOut | 是 | 直接显示/隐藏 |

**实现要点**

- **阴影**：任何改变尺寸的弹簧期间，`hasShadow = false`，改用 content layer 的 `CALayer` 阴影（`shadowPath` 每帧按 bounds 更新，GPU 便宜）；落定后恢复窗口阴影并 `invalidateShadow()` 一次。现在每次 `setFrame` 后都调 `invalidateShadow()`，120Hz 下会闪烁。
- **displayLink 生命周期**：`NSView.displayLink(target:selector:)` 会持有 target，`remove()` 时必须 `invalidate()`，否则钉图泄漏；加进 `.common` mode，否则菜单跟踪期间冻结；落定后停掉，不要空转 120Hz。
- **已实测**：App 不活跃时 displayLink 不节流，100.4Hz 满帧（§10）。`NSView().displayLink(...)` 必须挂在已上屏的视图上，脱离窗口的视图永远不 tick。
- **减弱动态**：走 `ReduceMotion.duration()`，为 0 时直接 `setFrame` 并**同步**调用 completion（不要用 0 时长动画组，completion 会晚一拍）。peek、×、脉冲全部直接落终态。

---

## 7. 大预览 → 钉图的交接

这是主路径（底栏按钮就在大预览里），必须做到无闪。

1. `.large` 的 `PreviewContent` 补上 `onImageLoaded`，`PreviewWindow` 持有 `DecodedImage`；`PreviewContent.decoded` 目前是私有的，要开口。
2. 底栏「钉住」→ `PreviewWindow.pinPayload()` 返回 `(DecodedImage, imageRect)`，`imageRect` = 窗口 contentRect 去掉 28pt 底栏与分隔线，经 `GeometryReader` 的图片 rect 换算成屏幕坐标。**不是窗口 frame**——窗口含底栏，直接用会前几帧变形。
3. 同步创建 `PinWindow`：`alphaValue = 1`、`hasShadow = false`、同一 surface，放在 `imageRect`，`orderFrontRegardless()` + `displayIfNeeded()` + `CATransaction.flush()`。
4. 下一个 runloop tick 再 `orderOut()` 预览（宁可重叠一帧，不要中间空一帧），然后阴影 0.2s 淡入。
5. 只在预览处于 1.0 缩放时交接；已缩放/平移时钉「适应尺寸」的那张。
6. **验收必须逐帧**：`screencapture -v` 或 cua-driver 录屏，确认交接帧无闪烁、无底栏高度形变。这是 CLAUDE.md 的「推导不等于验证」硬约束。

---

## 8. 功能取舍

**保留**：IOSurface 作 `layer.contents`；`SquircleMaskView`；`clampOnScreen`；右键菜单骨架与 `ContextMenuItemTarget`；`.nonactivatingPanel`；PinDock 的纵向堆叠与压缩；`earWidth` 竖条形态。

**删除**：双击空格与 `lastSpaceAt`；晃 4 次拖出（`reversals`）；`fadeOutForDrag`；拖拽结束一律 `remove()`；`edgeProgress` / `growRamp` 拖动形变；72pt 强制贴边；双指横滑贴边；`peekLinger` 光晕；40ms 轮询 Task；双击关闭；复制/拖出读 `item.imageData`；`magnify`。

**新增**：⌘P；底栏「钉住」；`entryId` 索引去重；悬停 ×；⌥+拖动拖出；收边高亮区；只认外侧边；`didChangeScreenParameters` 重建；「关闭全部钉图」；FrameSpring；钉图 PNG 落 Caches。

**不做**：关闭撤销；鼠标穿透；透明度；跨重启恢复；Tab 切换钉图；方向键微移；菜单栏计数；甩动收边；钉图间 z 序手动调整。

---

## 9. 边界情况

- **多屏内侧共享边**：不可收边，菜单项置灰。
- **拔显示器 / 改分辨率**：见 §3；贴边的迁到主屏同侧外侧边。
- **钉图数量**：上限 6 张，超出 toast。贴边时把 surface 换成 ≤300pt 缩略图并释放原 surface，展开/peek 时按需重新解码——单张预览预算 surface 约 16MB，6 张不换会到 100MB 量级。
- **条目被删除 / 清空 / 撤销重插**：钉图靠自己的 PNG 存活，复制与拖出不受影响；这是有意的。
- **复制**：写 `public.file-url`（`monitor.rs` 忽略文件粘贴板，不会重复入库）。若以后改成写 `public.png` 数据，必须补自写抑制。
- **拖出取消 / 成功**：钉图都留在原处。
- **拖拽图像**：`setDraggingFrame(_:contents:)` 可以直接传 IOSurface——本机 A/B 实测缩略图渲染正常（SDK 文档允许 contents 为 CALayer 接受的任何对象）；此前「会空白」的记录无实测支撑，已作废。
- **图仍在编码（dbId == 0）**：toast，不钉。
- **极短/极宽图**：按矩形框适应（同预览规则），不按最长边。
- **100% 视图**：= 源像素 / backingScale；超过屏幕时按「适应窗口」处理，菜单项改名。
- **App 退出 / 崩溃**：启动时按 mtime 清理 `Pin/` 下超过 24h 的文件。
- **无障碍**：钉图没有键盘路径，右键菜单即 AX 入口；× 要有 `accessibilityLabel`。

---

## 10. 步骤 0 实测结果（2026-12-02，真实 App）

三项前提在真机上验证，探针代码已全部移除。

| 前提 | 结论 | 证据 |
|---|---|---|
| 非激活面板上 `.activeAlways` TrackingArea 是否收到 enter/exit | **成立** | 钉图窗口在 `NSApp.isActive == false`（前台是 Arc/WorkBuddy）时连续收到 `mouseEntered` / `mouseExited`，计数各 32 次；在窗口上移动、移出、再移入都触发 |
| 前台是别的应用时 `NSView.displayLink` 是否被节流 | **不节流** | 分两段统计：激活段与不激活段分别记数。不激活 3.01s 内 302 帧 = **100.4Hz**，与主屏刷新率 100Hz 一致 |
| 非激活状态下钉图窗口的右键菜单能否弹出并执行 | **成立** | 真实右键在 `appActive=false` 时弹出完整菜单（复制图片/放大/缩小/原始大小/贴边/关闭钉图）；点「贴边」后窗口随即从 (1113,271,394×674) 变为贴边态，日志出现 `menu closed` |

补充观察（影响实现）：

- `NSView().displayLink(...)` 在**未挂上窗口**的视图上永远不 tick。必须挂在已上屏的 `pinView` 上，探针第一次失败就是这个原因。
- 屏幕坐标系：主屏 2048×1152 @2x，副屏 1470×956 在 (2048, -194)。`CGEvent` 与 `NSScreen.frame` 都用点坐标，别混像素。
- 钉图窗口不在 AX 树里（`element_count: 0`），`ax_window_unresolved`。所有对钉图的自动化都必须走真实鼠标事件或像素，不能靠 AX。

因此 §6 里「displayLink 若被节流则改 Timer」的备选分支可以删除；`peek` 的隐藏仍按 §3 用 120ms Timer，因为窗口平移不产生 enter/exit，这与 displayLink 无关。

---

## 11. 落地顺序

每阶段都在真实 App 里验证「改前失败、改后成功」。任何会写库的实测先 `sqlite3 .backup` 备份并核对行数。

0. **~~先验证三个前提~~ 已完成**，结论见 §10：TrackingArea 可用、displayLink 不节流、右键菜单可用。
1. **触发**：⌘P（守卫之前）、底栏按钮（含 `onPin` 穿透与 `minimumWidth` 重算）、提示栏与设置页说明、删除双击空格、`entryId` 索引去重、落点 40% 与夹回。只动 `HistoryPopupContent*` / `PopupHostingView` / `PreviewWindow` / `PreviewContent` / `PreviewFooterBar`。
2. **像窗口**：置顶、悬停 ×、双击调大小（`fullSize` 改为源像素尺寸，现在存的是已封顶的目标尺寸，双击是空操作）、缩放夹边、右键菜单补「另存为…」「关闭全部」、删除双击关闭。
3. **文件与拖出**：钉住时后台落 PNG；复制/拖出改用 Drag 目录的独立临时文件；拖出改为 ⌥+拖动；删除晃动检测与 `fadeOutForDrag`；拖拽图改 `NSImage`。
4. **收边重做**：`visibleFrame`、外侧边判定、收边高亮、删横滑与拖动形变、删轮询改 TrackingArea+Timer、peek 贴边平移、拖 peek 时先收耳、轨重排保留 peek、屏幕参数监听。
5. **动画**：FrameSpring + displayLink + layer 阴影；替换 `animateFrame` / `appear`；全部过渡与减弱动态路径。
6. **大预览交接**：`onImageLoaded` 开口、`pinPayload()`、逐帧录屏验收。
7. **收尾**：内存上限与贴边降级解码、CHANGELOG 按新交互重写（只写净变化）。
