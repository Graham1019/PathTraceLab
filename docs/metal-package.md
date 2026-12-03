# macOS arm64 · Metal 可移动运行包

在 Apple Silicon Mac 上将整个 ZIP 解到同一目录，再从解包目录启动。最低部署目标是 macOS 15.0。viewer 默认使用包内的离线着色器。正常启动直接运行 `bin/pt_metal_viewer`；与其他图形开发任务共用一台 Mac 时，使用随包提供的 Python 3 锁启动器，它会覆盖窗口的整个生命周期。

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer
```

在 viewer 关闭并释放锁后，可分别检查 GPU 设备、ABI 和离线输出。以下 `cornell` 是输出文件的主文件名。PNG 对应曝光后的显示图，PFM 保存线性 RGB，JSON 给出实际采样数、generation、backend 与源码 SHA。

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --device
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --probe
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --headless --scene cornell --integrator mis --accel sah --width 96 --height 72 --spp 16 --seed 73 --output cornell.png
```

`bin/pt_cli` 是相同提交编译的 CPU 参考。GUI 操作和人工验收见 [Metal viewer](metal-viewer.md) 与 [验收清单](metal-acceptance.md)。Apple 系统框架与系统动态库由 macOS 提供。三组场景的几何、材质、相机和发射体随二进制程序生成。来源说明在 [资产说明](ASSET_LICENSES.md) 与 [依赖清单](DEPENDENCIES.md)。原 OpenGL viewer 及其 GLFW、Dear ImGui 许可随单独的 CPU 桌面包交付。

## 安装清单

| 成员 | 用途 |
|---|---|
| bin/pt_cli、bin/pt_metal_cli、bin/pt_metal_viewer | 三个原生 arm64 Release 可执行文件 |
| share/pathtracelab/pt.metallib | 编译后的计算、诊断和显示入口 |
| share/pathtracelab/metal-build.json | 着色器编译时的 Git SHA、构建输入脏状态、源文件和库哈希、工具链及编译选项 |
| scripts/with_lab_lock.py | GrahamGraphicsLab 跨进程文件锁 |
| README.md、docs 下的 BUILD、DEPENDENCIES、ASSET_LICENSES、USER_ACCEPTANCE、RENDERING_CONVENTIONS | 项目说明、资源与验证约定 |
| docs/metal-package.md、docs/metal-viewer.md、docs/metal-acceptance.md | Metal 包、操作和验收说明 |
| manifest.json | 以上 15 个安装文件的大小与 SHA-256、平台、版本、场景、构建收据和链接依赖 |

每个二进制的 `--version` 应打印同一个 40 位小写 Git SHA 与 `Release`。Metal CLI 和 viewer 从可执行文件相对位置查找离线库。MTL 资源加载不依赖当前工作目录、源码树或 Xcode。Python 3 用于锁启动器与开发侧验证脚本。

## 构建和核验

在目标源码的干净工作树根目录执行。编译端使用配有 `metal` 和 `metallib` 的 Xcode。以下命令假设 Shell 当前的 `SOURCE_SHA` 对应该次构建提交。

```sh
SOURCE_SHA="$(git rev-parse HEAD)"
python3 scripts/with_lab_lock.py build -- cmake --preset mac-metal-release
python3 scripts/with_lab_lock.py build -- cmake --build --preset mac-metal-release --parallel 3
stage_dir="$(mktemp -d '/private/tmp/PathTraceLab Metal stage.XXXXXX')"
cmake --install build/mac-metal-release --config Release --prefix "$stage_dir"
python3 scripts/metal_package.py create "$stage_dir" "PathTraceLab-Metal-arm64-$SOURCE_SHA.zip" --sha "$SOURCE_SHA"
```

CMake 在离线编译 metallib 后生成 `metal-build.json`，其中保留 SDK、Xcode、Metal 编译器、主机 C++ 编译器、CMake、MSL 2.4 数值选项和提交身份。create 对照收据验证库摘要、MTLB 标识、内部声明的长度和所需入口。随后它读取每个 Mach-O 的部署版本、SDK 和动态链接记录，拒绝安装树之外的非系统依赖，并运行全部三个 `--version`。归档采用固定的成员次序、时间戳和权限。脚本先在目标卷的临时路径解包复验，再一次性发布到尚未使用的 ZIP 文件名。

解包核验可在仓库外带中文和空格的目标路径执行。将命令中的 SHA 和归档摘要设为对应 CI 构建报告或制作者提供的完整值。目标目录须为新建或空目录。

```sh
python3 scripts/metal_package.py verify "PathTraceLab-Metal-arm64-$SOURCE_SHA.zip" \
  "/private/tmp/PathTraceLab 离线验证 $SOURCE_SHA" --sha "$SOURCE_SHA" --archive-sha256 "$ZIP_SHA256"
```

verify 按固定成员清单检查文件类型、权限、大小、CRC、SHA-256 以及清单与实际 Mach-O、metallib 的一致性。Mac arm64 会再次执行三份程序的版本检查；其他主机的报告注明 `not_run_foreign_host`。真实 GPU、可见窗口、相机交互和最终导出的检查要在有设备与桌面的 Mac 单独执行。包内 `manifest.json` 可追溯构建输入，外部发布的 ZIP 摘要用于核对所收到的归档字节。

普通启动的真实窗口证据可由源码树中的 `tests/metal_ordinary_window.swift` 重现，命令见 [Metal 窗口与交互](metal-viewer.md)。它仅操作本次启动的 viewer；包内不需要开发工具来运行普通窗口或渲染 CLI。

## MT7 源码身份与安装文件

Metal 构建版本头、着色器收据和打包入口共用同一组 Git 输入。范围包括工程及工作流、主机和 shader 源码、构建与打包脚本、测试及随包文档。输入目录内尚未跟踪的文件也会影响身份，包括被忽略的头文件。独立 build、stage、out 和 artifacts 目录中的产物可继续保留。

链接结束后，第二版构建收据记录实际可执行文件和随包源码文件的 SHA-256。创建 ZIP 时再次检查当前提交与工作树，将暂存脚本和文档与 Git blob 逐字节比较，并核对编译输入、metallib 及已链接程序的哈希。仓库外验证依靠收据、清单和单独提供的 ZIP 摘要。旧版归档仍可用其原收据复核。
