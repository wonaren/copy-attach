import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const input = process.argv[2];
if (!input) {
  console.error("用法：node scripts/statechart_render.mjs <chart.mmd>");
  process.exit(2);
}

const pelePath = path.join(os.homedir(), ".cache/statechart/pele/node_modules/pele/dist/pele.js");
if (!fs.existsSync(pelePath)) {
  console.error(`缺少 pele@1.9.0：${pelePath}\n安装：npm install --prefix ~/.cache/statechart/pele --no-audit --no-fund --save-exact pele@1.9.0`);
  process.exit(2);
}

const renderDocPath = path.join(root, ".agents/skills/statechart/references/render.md");
const renderDoc = fs.readFileSync(renderDocPath, "utf8");
const styleMatch = renderDoc.match(/```css\n([\s\S]*?)\n```/);
if (!styleMatch) {
  console.error(`未找到渲染样式块：${renderDocPath}`);
  process.exit(2);
}
const styleBlock = `<style>\n${styleMatch[1]}\n</style>`;

const source = fs.readFileSync(input, "utf8");
const { render } = await import(pathToFileURL(pelePath).href);
const result = render(source, { limit: 1_000_000, outputLimit: 8_000_000, maxEdges: 10_000 });
if (!/<svg\b[^>]*>/.test(result.svg)) {
  console.error("Pele 输出缺少根 <svg> 元素");
  process.exit(2);
}
const svg = result.svg.replace(/(<svg\b[^>]*>)/, `$1\n${styleBlock}`);
const output = path.join(path.dirname(input), `${path.basename(input, path.extname(input))}.svg`);
fs.writeFileSync(output, svg);
console.log(`${output} ${result.width}x${result.height}`);
