# 更新日志嵌入视频

更新完成小窗与 GitHub Release 页都支持内嵌播放视频。流程：

1. **压缩**（720p、无声、faststart，屏幕录制一般 3–6MB）：

   ```bash
   ffmpeg -y -i 原始视频.mp4 -vf "scale=-2:720" -c:v libx264 -preset slow -crf 24 \
     -pix_fmt yuv420p -movflags +faststart -an videos/changelog/<名字>-<宽>x<高>.mp4
   ```

   文件名**必须**以 `-宽x高.mp4` 结尾（如 `-1108x720.mp4`）——弹窗靠文件名确定宽高比，写错会变形。

2. **封面图**（视频加载前的占位，避免黑帧）：

   ```bash
   ffmpeg -y -ss 2 -i videos/changelog/<名字>-<宽>x<高>.mp4 -frames:v 1 -q:v 4 \
     videos/changelog/<名字>-<宽>x<高>-poster.jpg
   ```

3. **写入 CHANGELOG.md**（HTML 原样进入 Release body，GitHub 页也会渲染成播放器）：

   ```html
   <video src="https://cdn.jsdelivr.net/gh/wonaren/copy-attach@master/videos/changelog/<名字>-<宽>x<高>.mp4" poster="https://cdn.jsdelivr.net/gh/wonaren/copy-attach@master/videos/changelog/<名字>-<宽>x<高>-poster.jpg"></video>
   ```

   放在对应小节条目之后、`###` 下一小节之前，视频会归入该小节。URL 用 `@master` + 版本化文件名：jsdelivr 对 master 有缓存，但每次发版文件名不同所以天然失效不了旧内容。两个文件必须**先于 release 推送进 master**（打 tag 前 commit 并 push），否则首次发布时 CDN 拉不到。

4. jsdelivr 单文件上限 20MB，超出请进一步压缩（降 crf 或分辨率）。
