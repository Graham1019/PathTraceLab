# 构建与运行

## CPU 核心与 OpenGL 桌面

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

## Apple Silicon 原生 Metal

解压 Metal ZIP 后，从包根目录运行以下命令。第一条启动普通窗口，关闭窗口后可依次运行两条数值命令。包内 `pt_cli` 提供同源 CPU 对照。每次保存都会写出同名 PNG、PFM 和参数 JSON。Metal 包内的 `docs/metal-package.md` 列出文件清单，`docs/metal-viewer.md` 列出窗口快捷键。

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --device
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --headless --scene gallery --integrator mis --accel sah --width 320 --height 220 --spp 64 --seed 73 --output metal-gallery.png
```

从源码构建时使用完整 Xcode 和可用的 `metal`、`metallib`。可在当前 shell 设置 `DEVELOPER_DIR` 为选定 Xcode 内的 `Contents/Developer`。两个专用预设的部署目标为 macOS 15.0、arm64、MSL 2.4。Release 的构建、CPU 回归与安装命令如下。Debug 使用 `mac-metal-debug` 和对应构建目录。

```sh
python3 scripts/with_lab_lock.py build -- cmake --preset mac-metal-release
python3 scripts/with_lab_lock.py build -- cmake --build --preset mac-metal-release --parallel 3
python3 scripts/with_lab_lock.py build -- ctest --test-dir build/mac-metal-release -C Release --output-on-failure
python3 scripts/with_lab_lock.py build -- cmake --install build/mac-metal-release --prefix out/mac-metal
```

`PT_METAL` 控制库和 Metal CLI，`PT_METAL_VIEWER` 控制原生窗口。CPU 预设 `debug`、`release`、`desktop` 都显式关闭两者。仅安装 Command Line Tools 的开发机可使用匹配源码的 CI 安装树。开发期还可向已构建的 Metal 程序显式传入 `--development-shader` 和由 `scripts/expand_msl.py` 展开的 MSL 文件。该模式使用系统运行时编译，普通包启动读取预编译 `pt.metallib`。[依赖与版本](DEPENDENCIES.md)

共享 Mac 上，CPU/离线 MSL 的重型构建与 CPU 检查从外层使用 `build`，真实设备与窗口使用 `gpu`，正式计时使用 `benchmark`。启动器持锁至进程组退出，占用冲突返回 75。Windows 和 Linux 的 CPU 构建按上节命令执行。
