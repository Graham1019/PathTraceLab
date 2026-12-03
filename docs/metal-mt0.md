# MT0 · Metal 工具链、ABI 与窗口探针

本文记录 2026-12-02（上海时间）的检查点 `6dab57363d079390badc2e3bfe901fc6b27e1172`。在这一版上，Apple M5 Pro 和托管 Mac 的 Apple Paravirtual device 都实际执行了 ABI 内核。M5 Pro 的窗口收到了 drawable 的回调，但其呈现时间为零，窗口自动验证超时。各项证据按实测源码归档。[MT0 源码](https://github.com/Graham1019/PathTraceLab/tree/6dab57363d079390badc2e3bfe901fc6b27e1172) · [累计开发 PR](https://github.com/Graham1019/PathTraceLab/pull/2)

## CPU 起点

累计分支从 CPU Draft PR #1 的 `e10cd1fdb4818c4aeadfd1a247b2946a5a8b14e8` 建立，开工时 main 为 `a2b83d1ea3846b2cbad74b2842017ba6cbd83e1a`。旧 CPU 包和性能数据使用 `d214332423afad2fcedd60cb4da252de940d7619`。本次基线在新工作树独立构建，使用 M5 Pro、macOS 26.7.3（25G342）和 Apple Clang 21.0.0。Debug、Release、含 OpenGL viewer 的 Release 各通过 9/9 项 CTest。CPU 窗口以 960×640 点创建，实际 framebuffer 为 1920×1280 像素。23×17 个校验位置的 RGB 最大字节差为 0，交互日志记录了最小化、恢复和渲染中退出。本地文件为 `artifacts/mt0-baseline/build.log`、`window/pixel-check.json` 和 `window/interaction.json`（后两者相对于同一证据目录）。[CPU 基线树](https://github.com/Graham1019/PathTraceLab/tree/e10cd1fdb4818c4aeadfd1a247b2946a5a8b14e8) · [旧 CPU 包和性能归属](https://github.com/Graham1019/PathTraceLab/tree/d214332423afad2fcedd60cb4da252de940d7619/docs)

## 构建与仓库外复现

在 macOS arm64 工作树根目录执行以下命令。两个 Metal 预设都启用 Objective-C++、Metal CLI 与 MTKView，目标系统最低为 macOS 15.0。构建机需要同时提供 `metal` 与 `metallib`，可用进程级 `DEVELOPER_DIR` 指向已安装的 Xcode。CI 使用 Xcode 16.4（16F6）、macOS SDK 15.5、Apple metal 32023.620 和 MSL 2.4。构建参数为 `-std=macos-metal2.4 -mmacosx-version-min=15.0 -fno-fast-math`。本机 Command Line Tools 可以编译 Objective-C++，离线着色器使用 CI 工具链构建。[CMake 配置](../metal/CMakeLists.txt) · [CI 编译、安装和探针日志](https://github.com/Graham1019/PathTraceLab/actions/runs/46697896918)

```sh
python3 scripts/with_lab_lock.py build -- cmake --preset mac-metal-debug
python3 scripts/with_lab_lock.py build -- cmake --build --preset mac-metal-debug --parallel 3
python3 scripts/with_lab_lock.py build -- cmake --preset mac-metal-release
python3 scripts/with_lab_lock.py build -- cmake --build --preset mac-metal-release --parallel 3

stage_dir="$(mktemp -d '/private/tmp/PathTraceLab Metal 安装.XXXXXX')"
python3 scripts/with_lab_lock.py build -- cmake --install build/mac-metal-release --prefix "$stage_dir"
launcher="$PWD/scripts/with_lab_lock.py"
cd "$stage_dir"
bin/pt_metal_cli --version
python3 "$launcher" gpu -- bin/pt_metal_cli --device
python3 "$launcher" gpu -- bin/pt_metal_cli --probe
python3 "$launcher" gpu -- bin/pt_metal_viewer --self-test "$stage_dir/window-check"
python3 "$launcher" gpu -- bin/pt_metal_viewer
```

普通启动加载可执行文件旁的 `pt.metallib`，其次检查安装树中的 `../share/pathtracelab/pt.metallib`。程序从自身路径定位资源。安装树可以复制到其他目录，普通用户启动时只需系统 Metal 框架。开发期可另行向 CLI 的 `--probe` 或 viewer 显式传入 `--development-shader /绝对路径/mt0.metal` 以调试源码；此模式调用系统 `newLibraryWithSource`，设定 MSL 2.4 和 safe math。CLI JSON 的 `shader_mode` 分别标记 `metallib` 和 `development_source`。

CPU 的 `debug`、`release`、`desktop` 预设都关闭两个 Metal 开关。复验 CPU 基线时，在相应源码工作树用 `build` 模式包装 `cmake --preset debug`、`cmake --build --preset debug --parallel 3` 和 `ctest --preset debug`，Release 使用同名 release 预设。桌面用 `desktop` 预设，依赖覆盖见 [DEPENDENCIES](DEPENDENCIES.md)。可直接执行 `python3 scripts/validate_viewer.py build/desktop/viewer/pt_viewer artifacts/cpu-window`，该入口自行获取图形验证锁。

## 本机负载协调

| 启动模式 | host-load.lock | gpu-validation.lock | 用途 |
|---|---|---|---|
| `build` | 共享 | 无 | 编译、CPU 数值检查、离线 MSL 编译 |
| `gpu` | 共享 | 独占 | 实际 compute、窗口、图形自检 |
| `benchmark` | 独占 | 独占 | 正式采样，须独立启动 |

从外层运行 `python3 scripts/with_lab_lock.py [--timeout 秒] 模式 -- 命令 参数`。两把锁位于 `~/Library/Caches/GrahamGraphicsLab/`。启动器先尝试 host，再尝试 GPU；遇忙立即释放已取得的锁并返回 75。普通运行后若需正式计时，先结束当前实例并释放锁，再用 benchmark 模式启动。进程组内调用内部命令，启动器等待组内所有成员退出再收尾。协议回归使用独立临时 inode，入口为 `python3 -B tests/lab_lock.py -v`。

## 数据布局和一帧的所有者

ABI 内核的输入数组放在 buffer 0，输出数组在 buffer 1，有效元素数是 buffer 2 的单个 uint32。两种记录的对齐都为 16 字节、数组步长都为 32 字节。字段偏移以字节计。Host 端以 `sizeof`、`alignof` 和 `offsetof` 静态断言约束布局。[Host 定义](../metal/probe.hpp) · [MSL 定义与读写顺序](../metal/mt0.metal)

| 记录 | 字段 | 偏移 | GPU 类型和含义 |
|---|---|---:|---|
| 输入 | position | 0 | float4，四个 float32 |
| 输入 | id | 16 | uint32 |
| 输入 | flags | 20 | uint32 |
| 输入 | tag | 24 | uint32 |
| 输入 | reserved | 28 | uint32，测试时也赋独特值 |
| 输出 | positionBits | 0 | uint4，按 z、x、y、w 顺序返回原始浮点位 |
| 输出 | metadata | 16 | uint4，依次为 flags、tag、reserved、id |

Host 生成 96 组输入，给输出填充 `0xada5beef`，提交 3×32 个线程，有效元素为 67 个。GPU 对尾部 29 个线程提前返回。命令完成后 Host 读回并比较全部 768 个 uint32，要求逐位相符。错误消息包含记录下标、字段下标、期望和实测值。JSON 保留索引 0、33、66 的读回。比如末条的 metadata 期望为 `[2147483714, 2881486914, 4294967229, 4067]`，两台设备的实测完全一致。该探针没有矩阵或图元字段，场景与 BVH 的布局属于 MT1。

窗口由 MTKView 的 `drawInMTKView:` 进入，使用 drawable texture 的像素宽高。CPU 通过 encoder 的 `setBytes` 传入两个 uint32 尺寸。同一个 command buffer 先调用 `pt_pattern`，每线程为私有 float4 Film 写一个像素（步长 16，索引 y×width+x），然后用全屏三角形在 fragment 中读取 Film，写入 BGRA8Unorm drawable。MT0 图案的 R/G 是坐标渐变，B 每 32 像素在 0.25 和 0.75 之间切换。它只用于方向、分辨率和显示通路验证。

普通窗口通过 render pass 显示 Film。自检模式额外 blit drawable 到可读回缓冲，在命令提交前登记呈现回调。主线程等待完成后读取，测试 8 位定点量化时允许每通道 1 个码值误差。每次至多一帧在途，Frame 持有 command buffer 与读回存储，回调仅持有呈现记录。自检 PNG 的来源是 drawable 内容，不能用它推断物理屏幕是否点亮。关闭窗口后结束新提交并等待当前工作完成。[帧入口与证据写入](../metal/viewer.mm)

## 检查点实测记录

| 环境与程序 | 检查结果 |
|---|---|
| M5 Pro，26.7.3 (25G342)，本地 Debug，显式开发期源码 | `--device` 返回 Apple M5 Pro、统一内存、registry ID 4294968609。ABI 验证成功，67 个有效记录完全匹配，29 个尾记录保持哨兵。原始记录位于 `artifacts/mt0-development/6dab573/{device,probe}.json`。 |
| 托管 macos-15 arm64，15.8.2 (24H232)，Xcode 16.4，Release metallib | CI 以准确 head 检出并安装二进制与库，随后在实际提供的 `Apple Paravirtual device` 上执行探针。其硬件光追能力字段为 false；全部 67 个有效记录与 29 个保护记录通过。托管 CI 的普通窗口未运行。[Metal 作业](https://github.com/Graham1019/PathTraceLab/actions/runs/46697896918) |
| M5 Pro，本机运行同一份 CI Release staging | 包从 `/private/tmp/PathTraceLab MT0 离线 6dab573/` 加载安装树内的离线库，`--probe` 返回相同的有效与保护记录结果。原始输出为 `artifacts/ci-6dab573/probe.json`。 |
| M5 Pro，本地 Debug 与 CI Release 的窗口自检 | 两次记录均有 481×321 点、962×642 drawable 像素、窗口处于可见状态、提交 10 帧，最近 command 状态为 Completed。呈现回调报告的时间为 0，9 次重试后仍超时。此 SHA 的真实显示门槛待验证。两个原始记录分别为 `artifacts/mt0-development/6dab573/window/mt0-metal-window-failure.json` 与 `artifacts/ci-6dab573/window/mt0-metal-window-failure.json`。 |
| 跨平台 CPU Release 与 CPU 桌面包 | macOS、Windows、Linux 的核心 CI 成功；macOS、Windows 桌面构建、安装和包校验成功。Windows 实际显示与 Linux 桌面未运行。[CPU 与桌面作业](https://github.com/Graham1019/PathTraceLab/actions/runs/46697897028) |

CI staging 的内部文件为 `artifacts/ci-6dab573/metal-stage-6dab57363d079390badc2e3bfe901fc6b27e1172.tar.gz`，117173 字节，SHA-256 为 `96f953281ada9b70ae7836d360e0b2871feb0c90d377a3c6e2d046ffc02f23b9`。其中 `pt.metallib` 的 SHA-256 为 `50a7a4cd6455cdb5bb376e530b3397c70b418fdba61a52582b0c09dd282003a8`。这份阶段制品用于诊断棋盘及 ABI，自身版本和日志均对应本页开头的源码。CPU/Metal 同等任务计时、路径追踪图和最终运行包需在各自阶段另行验证。[CI 制品入口](https://github.com/Graham1019/PathTraceLab/actions/runs/46697896918)

## 已验证的修复

`9f6dcc2e5d9d2a51fd22ddbb1634a97eeb7dff65` 显式设置 MTKView 的 `presentsWithTransaction=NO`，在单一命令缓冲上调用 `presentDrawable:`，并给显示层指定 sRGB 色彩空间。先前失败时仅截取了本进程窗口，截图含标题栏，600 个棋盘单元采样点的 RGB 通道最大差为 6/2/1；该诊断保存在 `artifacts/ci-6dab573/compositor/`。修复后无需屏幕录制即可验证。两次本机 Debug 窗口及解出的 Release 安装树都在一个提交后收到正呈现时间。每次对同一 drawable 全图进行独立读回，617604 个像素的最大通道误差为 0。原始 Debug 日志位于 `artifacts/mt0-9f6dcc2/`，Release 位于 `artifacts/ci-9f6dcc2/`。下图为 CI 制品在 M5 Pro 上显示的 Metal drawable 内容。[源码与 CI 安装](https://github.com/Graham1019/PathTraceLab/actions/runs/46698948378)

![MT0 Metal drawable 渐变与棋盘](evidence/metal/mt0/mt0-metal-window.png)
