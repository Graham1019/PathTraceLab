# CPU 图像预览

`pt_viewer` 使用 GLFW 的 OpenGL 4.1 Core 双缓冲窗口。Film 的顶部扫描行对应纹理 v=0，最近邻取样直接显示 CPU 已转换的 RGB8。ImGui 的顶点位置采用逻辑窗口坐标，OpenGL viewport 使用实际 framebuffer 像素。关闭窗口时，先在当前 context 中删除纹理并关闭 ImGui 后端，再销毁 GLFW 窗口。

本机真实窗口验证可使用下面的命令，两个参数分别是构建出的 viewer 和独立的证据目录。

```sh
python3 scripts/validate_viewer.py ./build/desktop/viewer/pt_viewer ./artifacts/window-check
```

macOS 脚本在启动前获取 `~/Library/Caches/GrahamGraphicsLab/gpu-validation.lock` 上的排他 `flock`。父进程和 viewer 共同持有描述符，viewer 退出后释放。超时只报告锁忙，锁文件可长期存在。

`--self-test DIRECTORY` 将 23×17 测试图绘制到真实窗口，在 swap 前读回 GL_BACK，依次对照每个源像素中心处的三个字节。失败会返回非零并报告坐标。脚本将原始 framebuffer RGB 编码为 PNG 方便查看。`pixel-check.json` 保存逻辑/物理尺寸、上下文版本、对照像素数和最大字节差。此项用于验证显示的通道、方向、输入像素到屏幕像素的映射和传递曲线。

## 渐进预览

启动 `pt_viewer` 后，左侧可以选择场景、估计器、加速结构与 Film 分辨率。按住左键在图像上拖动可环绕，图像上的滚轮可缩放。侧栏控件接管自身鼠标事件。Home 恢复场景初始视角，Reset film 用相同的参数和 seed 重新开始。Pause 请求暂停，Resume 从已经提交的样本继续。

曝光单位为 EV。调整曝光会从当前线性 Film 重建 RGB8 纹理，显示保持固定的 Reinhard 曲线与 sRGB 编码。Save PNG + PFM 将当前显示样本的 PNG、线性 PFM 及 JSON 写到输出路径的同一主文件名下。内置相机、积分器、加速方式、分辨率和场景变化都会启动新的 generation。UI 切换时暂时隐藏前一张图，直至新世代首次发布。纹理上传刷新间隔为 80 ms，采样线程独立运行。

调整窗口尺寸按 Film 的纵横比缩放图像，保留采样。选择新的 Film 尺寸会重新采样。最小化或 framebuffer 零尺寸时，viewer 请求暂停渲染并等待 GLFW 事件；恢复窗口后沿用最小化前的暂停选择。窗口退出时 Renderer 先取消并 join，随后释放 GL。

## 窗口交互回归

`--self-test DIRECTORY` 的第二部分在渲染期间注入 ImGui 鼠标位置、按键与滚轮事件，检查图像内拖动、缩放和侧栏捕获。验证还切换场景、积分器、BVH 与分辨率，调用系统窗口缩放、最小化和恢复，检查暂停后的采样数、继续后的增长以及曝光调整后的 Film，再保存展台图片、读取窗口 framebuffer，并在仍有待采样任务时关闭窗口。用户手动操作仍列在验收清单中。

`interaction.json` 的 CPU render seconds 取自当前 Film 的快照。贴图转换、纹理上传调用、ImGui 绘制提交与 swap 分别记录主线程墙钟均值；swap 可能包括刷新同步等待。屏幕捕获的读回不计入 draw submit 指标。`gallery-framebuffer.png` 为真实 GL_BACK 读回，`viewer-save.png` 为 Film 显示导出，`viewer-save.pfm` 为线性数据。
