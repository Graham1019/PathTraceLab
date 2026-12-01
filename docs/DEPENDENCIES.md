# 依赖与离线构建

核心仅需 C++20 编译器、CMake ≥3.24 和系统线程。PNG、PFM 均为本仓库实现。测试使用 Python 3 标准库。本机已实测 Apple Clang 21.0.0 和 CMake 4.4.3。Linux 与 Windows 编译器版本可在对应 CI 配置日志中查看。

| 桌面依赖 | 固定源提交 | 归档 SHA-256 | 许可 |
|---|---|---|---|
| GLFW 3.4 | 7b6aead9fb88b3623e3b3725ebb42670cbe4c579 | 169d49096e339caabbc12e1762273c5cb9130a535a282ba46cf5c14ab6e55694 | zlib/libpng |
| Dear ImGui 1.91.9b | f5befd2d29e66809cd1110a152e375a7f1981f06 | 85f4ce357df05bcc331b587f01976f47fb55f19fadf477a7907289686bc3f4c8 | MIT |

下载地址与哈希写在 cmake/ViewerDependencies.cmake。源码来自 [GLFW](https://github.com/glfw/glfw/tree/7b6aead9fb88b3623e3b3725ebb42670cbe4c579) 与 [Dear ImGui](https://github.com/ocornut/imgui/tree/f5befd2d29e66809cd1110a152e375a7f1981f06)。二者静态链接到 viewer，安装包保留各自的原始许可。OpenGL 和窗口框架来自操作系统。

离线桌面构建可将两份哈希已核对的归档解压，然后配置以下覆盖。核心预设从不进入 FetchContent。

```sh
cmake --preset desktop -DFETCHCONTENT_SOURCE_DIR_GLFW=/absolute/glfw-source -DFETCHCONTENT_SOURCE_DIR_IMGUI=/absolute/imgui-source
cmake --build --preset desktop --parallel 4
```

## Apple 原生后端

Metal 目标使用 Apple 的 Objective-C++ 编译器、Foundation 和 Metal。原生窗口使用 AppKit、MetalKit、QuartzCore、CoreGraphics、ImageIO 和 UniformTypeIdentifiers。窗口生命周期验证通过 macOS 系统 libz 解码导出的 PNG，并比对线性 PFM。上述框架和动态库随操作系统提供。原生 Metal 构建使用仓库内 shader 源码和程序化场景。[构建选项](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/metal/CMakeLists.txt) · [包依赖清单](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-package.md)

离线 shader 使用 MSL 2.4、macOS 15.0 arm64 目标和 `-fno-fast-math`。工作流以进程级 `DEVELOPER_DIR` 选择 Xcode 16.4，记录实际 SDK、编译器及产物来源。MT0 的 CI 记录为 Xcode 16.4（16F6）、macOS SDK 15.5、Apple metal 32023.620。CLT 的 macOS SDK 可用于 Objective-C++ 开发；普通 Metal 构建额外要求可调用的 `metal` 和 `metallib`。分发包含预编译 shader，用户可在支持的 Mac 上直接运行。[工具链实测](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-mt0.md) · [Apple Metal Toolchain 安装说明](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)
