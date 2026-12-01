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
