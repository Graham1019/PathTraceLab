# 构建与运行

解压桌面包后，可直接运行 bin/pt_viewer（Windows 用 bin/pt_viewer.exe）。CLI 可在输出目录下执行，目标父目录需已存在。

```sh
./bin/pt_cli --headless --scene cornell --width 240 --height 240 --spp 64 --threads 4 --output cornell.png
```

CPU CLI 默认只创建新文件。在上例中，若 cornell.png、cornell.pfm、cornell.json 任意一个已经存在，命令会列出冲突并退出。加 `--overwrite` 可授权替换命令开始时检查到的普通文件。窗口会列出需要替换的完整路径供确认。取消会保留原文件。若确认后有新的同名文件、已列文件被替换或大小、修改时间改变，请重新检查后再保存。

导出器先在目标目录的独立暂存目录完成编码，然后逐文件以禁止覆盖的移动操作发布。已授权的旧文件先移到暂存区，校验实际移动的文件身份后才发布新文件。多个文件间的可见性和断电恢复不具备事务保证。写入失败会尝试恢复旧文件，若并发修改阻止恢复，错误会给出保留备份的位置。

从源码构建的最短流程如下。Linux、macOS 的 CLI 位于 build/release/pt_cli，Visual Studio 多配置生成器位于 build/release/Release/pt_cli.exe。

```sh
cmake --preset release
cmake --build --preset release --parallel 4
ctest --preset release
cmake --preset desktop
cmake --build --preset desktop --parallel 4
cmake --install build/desktop --config Release --prefix out/desktop
```

Debug 使用同名 debug 配置、构建与测试预设。默认 release/debug 均将 PT_VIEWER 设为 OFF。无图形环境不会查询 OpenGL、下载依赖或初始化 GLFW。desktop 启用 GLFW、OpenGL 4.1 Core 和 Dear ImGui。离线依赖覆盖见 DEPENDENCIES.md。

可选场景有 cornell、gallery、lab 和用于像素校验的 pattern。估计器 bsdf、nee、mis；诊断输出 albedo、normal、depth。加速器 brute、equal、sah。--time-ms 给完整 pass 设定墙钟预算，--spp 同时作为硬上限。每个输出主文件名同时生成显示 PNG、线性 PFM、元数据 JSON。用 --help 查看完整接口，--version 显示编译时的 Git SHA 与配置。三个内置场景和预览器可以脱离仓库运行。

交互中拖动图像环绕，滚轮缩放；切换场景和 Film 分辨率重置累计。窗口大小可以独立调整。曝光调整保留线性数据。展台的 Copper roughness 控件会重置采样；CLI 可用 --gallery-roughness 在 [0,1] 内复现，默认 0.27。首次下载的 macOS 包可能受 Gatekeeper 管理；本轮交付为本机和 CI 构建的开发包。

仅对 CPU 并行核心执行 ThreadSanitizer 的命令如下。

```sh
cmake -S . -B build/tsan -DPT_TSAN=ON -DPT_VIEWER=OFF -DCMAKE_BUILD_TYPE=RelWithDebInfo
cmake --build build/tsan --target test_parallel --parallel 4
ctest --test-dir build/tsan -R '^parallel$' --output-on-failure
```
