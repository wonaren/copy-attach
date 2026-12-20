const size = (seq) => Object.keys(seq).length;

export const title = "粘贴队列 用户视角";

export const state = (v) => {
  if (v.phase === "idle") return "空闲";
  if (v.phase === "collecting") return `已选 ${size(v.queue)} 项`;
  if (v.phase === "dispensing") return `派发中 还剩 ${size(v.queue)} 项`;
  return "全部粘贴完成";
};

export const step = (action, from) => {
  if (action === "Toggle") return "按 ⌘C 选中或取消";
  if (action === "Start") return "按 Enter 或点开始";
  if (action === "Send") return "在目标应用按 ⌘V 粘贴当前项";
  if (action === "Skip") return "按 ⇧⌘V 跳过当前项";
  if (action === "Cancel") return from.phase === "collecting" ? "按 Esc 或点清空" : "双击 Esc 退出并清理";
  if (action === "ReturnIdle") return "完成提示消失";
  return null;
};

export const group = (v) => {
  if (v.phase === "collecting") return "已选";
  if (v.phase === "dispensing") return "派发中";
  if (v.phase === "idle") return "空闲";
  return "完成";
};

export const colors = {
  空闲: "teal",
  已选: "blue",
  派发中: "orange",
  完成: "purple",
};
