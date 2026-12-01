# PathTraceLab

C++20 CPU 渐进路径追踪器。相机停止后逐步收敛。Cornell Box 展示漫反射颜色串扰，Material Gallery 展示粗糙金属与玻璃，Sampling & BVH Lab 提供相同几何上的估计器和加速结构对照。

**运行包**解压后启动 `bin/pt_viewer`（Windows 为 `bin/pt_viewer.exe`）。拖动图像环绕、滚轮缩放，左栏切换场景和算法。在同一目录运行以下命令，可生成线性 PFM、显示 PNG 和参数 JSON。

```sh
./bin/pt_cli --scene gallery --width 320 --height 220 --spp 64 --threads 4 --output gallery.png
```

**从源码运行**时，核心预设只需 C++ 工具链和测试用 Python。桌面预设额外启用 GLFW 3.4、OpenGL 4.1 Core 与 Dear ImGui 1.91.9b。

```sh
cmake --preset release && cmake --build --preset release --parallel 4
ctest --preset release
cmake --preset desktop && cmake --build --preset desktop --parallel 4
```

| 任务 | 文档 |
|---|---|
| 启动、CLI 与离线依赖 | [BUILD](docs/BUILD.md) · [DEPENDENCIES](docs/DEPENDENCIES.md) |
| 颜色、方向、资产 | [渲染约定](docs/RENDERING_CONVENTIONS.md) · [来源](docs/ASSET_LICENSES.md) |
| 使用者验收 | [待勾选清单](docs/USER_ACCEPTANCE.md) |

仓库内还有 [架构](https://github.com/Graham1019/PathTraceLab/blob/feat/pt0-pt6-cpu-pathtracer/docs/ARCHITECTURE.md)、[验证](https://github.com/Graham1019/PathTraceLab/blob/feat/pt0-pt6-cpu-pathtracer/docs/VALIDATION.md)、[性能与收敛](https://github.com/Graham1019/PathTraceLab/blob/feat/pt0-pt6-cpu-pathtracer/docs/PERFORMANCE.md) 和 [分阶段证据](https://github.com/Graham1019/PathTraceLab/blob/feat/pt0-pt6-cpu-pathtracer/docs/AUTONOMOUS_PROGRESS.md)。

原生 Apple Metal 扩展的构建、阶段状态和手动操作入口见 [Metal 运行记录](docs/metal-mt0.md)、[开发进度](docs/AUTONOMOUS_PROGRESS.md) 和 [Metal 用户验收](docs/metal-acceptance.md)。
