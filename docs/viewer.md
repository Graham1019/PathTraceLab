# CPU 图像预览

`pt_viewer` 使用 GLFW 的 OpenGL 4.1 Core 双缓冲窗口。Film 的顶部扫描行对应纹理 v=0，最近邻取样直接显示 CPU 已转换的 RGB8。ImGui 的顶点位置采用逻辑窗口坐标，OpenGL viewport 使用实际 framebuffer 像素。关闭窗口时，先在当前 context 中删除纹理并关闭 ImGui 后端，再销毁 GLFW 窗口。

本机真实窗口验证可使用下面的命令，两个参数分别是构建出的 viewer 和独立的证据目录。

```sh
python3 scripts/validate_viewer.py ./build/release/pt_viewer ./build/window-check
```

macOS 脚本在启动前获取 `~/Library/Caches/GrahamGraphicsLab/gpu-validation.lock` 上的排他 `flock`。父进程和 viewer 共同持有描述符，viewer 退出后释放。超时只报告锁忙，锁文件可长期存在。

`--self-test DIRECTORY` 将 23×17 测试图绘制到真实窗口，在 swap 前读回 GL_BACK，依次对照每个源像素中心处的三个字节。失败会返回非零并报告坐标。脚本将原始 framebuffer RGB 编码为 PNG 方便查看。`pixel-check.json` 保存逻辑/物理尺寸、上下文版本、对照像素数和最大字节差。此项用于验证显示的通道、方向、输入像素到屏幕像素的映射和传递曲线。
