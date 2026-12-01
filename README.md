# PathTraceLab

在 Cornell Box 观察间接照明与颜色串扰，在 Material Gallery 调整粗糙金属、观察玻璃折射，在 Sampling & BVH Lab 比较光照估计器与遍历方式。两个后端共享三个程序化场景、相机和线性 HDR 输出协议。

| 后端 | 无窗口渲染 | 交互预览 |
|---|---|---|
| C++20 CPU | `pt_cli`，double 路径积分和累积，macOS、Windows、Linux | `pt_viewer`，OpenGL 4.1 桌面包，macOS、Windows |
| 原生 Metal | `pt_metal_cli`，float32 软件 BVH 和路径采样，Apple Silicon Mac | `pt_metal_viewer`，AppKit 与 MTKView 直接显示 GPU Film |

**Apple Silicon Mac** 使用 macOS 15 或更高版本。解压 Metal 包，在包根目录执行以下命令。拖动环绕，滚轮缩放，空格暂停或恢复，S 保存。Render Controls 面板可以切换场景、估计器、铜球粗糙度与曝光。Metal 包内的 `docs/metal-package.md` 和 `docs/metal-viewer.md` 分别附有校验步骤和窗口操作说明。

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer
```

**CPU 桌面包** 解压后启动 `bin/pt_viewer`，Windows 使用 `bin/pt_viewer.exe`。CPU CLI 可在输出父目录已存在时直接生成同名 PNG、线性 PFM 和 JSON。Metal 包也包含 `pt_cli`，可以在同一台 Mac 上复现参考结果。[构建与 CLI](docs/BUILD.md)

```sh
./bin/pt_cli --scene gallery --width 320 --height 220 --spp 64 --threads 4 --output gallery.png
```

[构建依赖](docs/DEPENDENCIES.md) · [渲染约定](docs/RENDERING_CONVENTIONS.md) · [资产来源](docs/ASSET_LICENSES.md) · [用户验收](docs/USER_ACCEPTANCE.md)

源码仓库记录了两条执行路径、各阶段实测 SHA 和性能实验。历史 CPU 测量、Metal 捕获与可移动包分别按对应源码归档。[架构](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/ARCHITECTURE.md) · [验证](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/VALIDATION.md) · [性能](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/PERFORMANCE.md) · [阶段记录](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/AUTONOMOUS_PROGRESS.md)
