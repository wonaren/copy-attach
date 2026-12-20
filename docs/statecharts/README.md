# 状态图（statechart）

用户可见的状态机用 [pstack 的 `statechart` 技能](https://github.com/cursor/plugins/tree/main/pstack)（Lauren Tan《All Code Is Slop (Except Mine)》）检查并画成 Mermaid 状态图。技能放在 `.agents/skills/statechart/`，Claude 通过 `.claude/skills/statechart` 软链接发现；用 `/statechart` 或下面的命令调用。

- 模型：`<功能>/<Name>.tla`、`<Name>.cfg`、`view.mjs`。状态名、箭头名和分组用用户能看懂的语言写。
- 生成结果：`rendered/<功能>/chart.mmd`、`chart.svg` 与 `report.md`。报告列出 TLC 探索的状态数、每条规则的成立情况，以及违反规则的最短路径。
- `--out` 必须指向不存在或空目录。

```bash
rm -rf docs/statecharts/rendered/paste_queue
bash scripts/statechart.sh docs/statecharts/paste_queue/PasteQueue.tla \
  --config docs/statecharts/paste_queue/PasteQueue.cfg \
  --view docs/statecharts/paste_queue/view.mjs \
  --out docs/statecharts/rendered/paste_queue
node scripts/statechart_render.mjs docs/statecharts/rendered/paste_queue/chart.mmd
```

`scripts/statechart.sh` 自动查找可用的 Java（或使用 `JAVA=`），并把固定版本的 `tla2tools.jar` 按 SHA-256 校验后缓存到 `~/.local/share/copyattach-statechart/`（或使用 `TLA2TOOLS=`）。退出码 0 表示模型里的规则全部成立；1 表示有规则被违反，报告给出最短路径；2 是工具或输入错误。

`scripts/statechart_render.mjs` 用 Pele 1.9.0 把 `chart.mmd` 渲染成同名的 `chart.svg`，并把技能 `references/render.md` 里的样式块放在根 `<svg>` 开头；缺少 Pele 时以退出码 2 报错。Pele 装在仓库外：

```bash
npm install --prefix ~/.cache/statechart/pele --no-audit --no-fund --save-exact pele@1.9.0
```

`chart.mmd` 是 Mermaid 源码，可在 GitHub 或支持 Mermaid 的查看器里渲染；`chart.svg` 是入库的图片版；TLC 日志不入库。`bash scripts/check_statechart.sh` 会重跑 TLC 与 SVG 渲染，并核对入库的 `chart.mmd`、`report.md`、`chart.svg` 与当前模型一致（已包含在 `verify.sh tools` 中）。状态图只证明模型里的规则；与真实实现是否一致，仍要按功能地图走真实 App 路径，对照截图、录屏和日志。

现有模型：

- `paste_queue/`：粘贴队列（模型常量最多 2 项，对应用户可见的「已选 N 项」「派发中 还剩 N 项」「全部粘贴完成」）。规则：队列无重复；已选和派发阶段队列非空，空闲和完成时队列为空；已送出的项不会回到队列；事件监听只在已选或派发阶段开启；没有死状态。

负例核对：把 `Cancel` 的 `activeTap'` 改成 `TRUE` 后重跑，退出码为 1，报告给出「空闲 → 已选 1 项 → 空闲」的最短违规路径，图中标记 `bugPath`。
