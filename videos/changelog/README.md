# 更新日志嵌入视频

更新完成小窗与 GitHub Release 页都支持内嵌播放视频。

## 核心事实

GitHub 渲染 release notes 时，**只对自己的附件系统（user-attachments）渲染 `<video>` 内嵌播放器**，外部 URL（jsdelivr 等）的 `<video>` 标签会被整个剥掉。因此视频必须传进 GitHub 附件系统：把 mp4 拖进 GitHub 网页上任何一个 markdown 编辑框（release 编辑器、issue、评论都行），它会自动上传并插入一行 `https://github.com/user-attachments/assets/<uuid>` 裸链接。把这行裸链接保留在正文里，GitHub 页面会渲染成内嵌播放器，应用弹窗读到 atom feed 里的 `<video>` 也会就地内嵌播放。

## 流程

1. **压缩**（720p、faststart；屏幕录制一般 3–6MB，GitHub 附件无明确大小限制但越小越好）：

   ```bash
   ffmpeg -y -i 原始视频.mp4 -vf "scale=-2:720" -c:v libx264 -preset slow -crf 24 \
     -pix_fmt yuv420p -movflags +faststart -an videos/changelog/<名字>-<宽>x<高>.mp4
   ```

   文件名**必须**以 `-宽x高.mp4` 结尾——弹窗靠它确定宽高比（user-attachments 的 URL 是 UUID，不含尺寸信息；feed 的 `<details>` 卡片里会保留原始文件名，解析器按出现顺序配对还原）。

2. **发布时手工上传**：打 tag、CI 建完 release 后，打开 `https://github.com/wonaren/copy-attach/releases/edit/v<版本>`，把压缩后的 mp4 拖进正文编辑框；GitHub 插入裸链接后，把它移动到对应小节条目下方，删掉 CHANGELOG 里同位置的占位链接，保存。

3. **CHANGELOG.md 里写什么**：发布前在对应小节放一行占位链接（纯文档意义，告诉读者这里会有视频；release 编辑时被裸链接替换）：

   ```markdown
   [▶ 演示视频（发布时上传后可见）](https://github.com/wonaren/copy-attach/releases/tag/v<版本>)
   ```

   不替换直接发也行——弹窗会把任何指向 mp4/user-attachments 的链接就地换成播放器，普通链接则原样显示为可点击文字，两条路径都不出错。

## 播放行为

- 弹窗内：就绪后**静音自动播放**（与 GitHub 一致），可暂停、进度、倍速、画中画、全屏；声音用户手动开。
- 宽高比：按 `-宽x高` 文件名还原；拿不到时兜底 16:9。
- jwt 签名地址 5 分钟过期，弹窗一律还原为稳定的 user-attachments 裸 URL 再播放（302 跳转链长期有效）。
