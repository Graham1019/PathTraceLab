# 验证

## PT0–PT6 CPU 首版

| 检查 | 证据与覆盖 |
|---|---|
| 输出 | tests/film_cli.py 独立解码 PNG 块、CRC、zlib、PFM 全通道、方向与曝光。tests/film_io.cpp 检查失败保存和并发保存的成组一致性 |
| 求交 | tests/geometry.cpp 和 geometry_bvh.cpp，6000 条固定射线与独立解析边界；详见 [geometry-validation](geometry-validation.md) |
| 三种估计器 | [独立积分、发光累计与定向负例](transport-estimators.md)。运行 python3 tests/transport_mutations.py，三个故意错误的实现均应被拒绝 |
| 材质 | [GGX 数值积分、Fresnel 和闭合玻璃](transport-materials.md)，包含 delta 后命中灯、正反界面与临界角 |
| 多线程 | tests/parallel.cpp，逐像素样本索引、顺序、计数，多线程/逆序 tile 位级对照。两个可控发布屏障覆盖过期回写窗口。macOS 核心 ThreadSanitizer 命令见 [BUILD](BUILD.md) |
| 窗口 | [测试方法](viewer.md)、[PT0 字节结果](evidence/pt0-window.json)、[PT5 交互记录](evidence/pt5-window.json)。真实 framebuffer 391 个源像素中心逐通道一致 |
| 安装包 | [格式与复验](package-format.md)。平台各自运行两个二进制版本检查，以及中文空格目录下的三场景 CLI |
| 人工结论 | [验收清单](USER_ACCEPTANCE.md) 全部 Pending |

Release 核心 CI 覆盖 macOS arm64、Windows x64、Ubuntu x64。desktop CI 在 macOS 和 Windows 构建；CI 中的窗口呈现 Not run。本地真实窗口为 macOS。Linux 交付 headless。三平台不承诺浮点图逐字节相同。初版冻结记录与实际包校验值见同目录下的 AUTONOMOUS_PROGRESS 与最终交付记录。

## 冻结源码的实际平台结果

冻结源码 `d214332423afad2fcedd60cb4da252de940d7619` 的五个 CI 作业全部通过。[原生构建及日志](https://github.com/Graham1019/PathTraceLab/actions/runs/46688060239)

| 环境 | 构建与 CPU 测试 | 桌面与可移动包 |
|---|---|---|
| 本机 M5 Pro，macOS 26.7.3，Apple Clang 21.0 | Debug、Release、含 viewer 的 Release 各 9/9；TSan 单独检查 parallel、film_io，2/2 | 本机包与下载的 CI Mac 包都在仓库外中文空格路径运行过真实窗口；本机包三场景 CLI 成功 |
| macos-15 arm64，Apple Clang 17.0 | 核心、桌面构建各 9/9 | 安装、两程序版本检查、往返校验、三场景 CLI、上传成功 |
| windows-2022 x64，MSVC 19.44 | 核心、桌面构建各 9/9 | 同样完成原生打包及 CLI，Windows 真实窗口与驱动呈现 Not run |
| ubuntu-24.04 x64，GCC 13.3 | headless Release 9/9，三场景实际输出 | Linux 真实窗口 Not run |

macOS 的两个真实窗口测试均通过同一文件描述符的排他 flock 协调图形实例。CI 包在本机的逻辑窗口为 960×640，物理像素 1920×1280，测试图 391 个像素的 RGB 最大字节差为 0。只改变曝光时保留样本，改变铜球粗糙度后生成新 Film，恢复最小化后继续累计，在 4096 spp 上限前关闭并 join。记录见 [本机包](evidence/pt6-window.json)、[下载的 CI 包](evidence/pt6-ci-mac-window.json)、[本机包真实 framebuffer](evidence/mac-window.png)。

本机包的 92 帧取样中，RGB8 转换、纹理上传调用、绘制提交、swap 墙钟均值分别为 0.4422、0.0382、0.0598、8.2176 ms。上传的统计分母为 14 次，绘制与 swap 分母为 92 帧。swap 包含显示同步等待。CPU 路径采样时间单独见各 Film 的 JSON 和 PERFORMANCE。

## 运行包

以下三个 ZIP 均以同一源码冻结提交构建。原生创建、解出校验后分别计算 ZIP 字节的 SHA-256。Mac CI 包和 Windows CI 包下载至本机复算后与 runner 一致。CI Mac 二进制的最低系统标记为 macOS 15.0，本机包为 26.0。Windows 包在 Mac 上做 PE 和字节校验，Windows 原生执行结果来自 CI。跨机 Gatekeeper、正式签名公证、Windows 真实窗口均留待使用者验证。

| 包 | ZIP 字节数 | SHA-256 |
|---|---:|---|
| [Mac arm64 · CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46688060239/artifacts/15509931740) | 577549 | eef61e7711a6181b5500a950b7c1448597017f7453ef24ad8a429a1897a24103 |
| [Windows x64 · CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46688060239/artifacts/15509277614) | 836088 | a57d700b17f6f78d7a0616c61ecf09bd54d86dd98ad67751321f1ecc6fef64fc |
| Mac arm64 · 本机 | 581810 | 9f3596c53bce0f44fa331c9c267a3e12fd032fbcc20a6799471db8fd1fe984ec |

GitHub 下载的工作流制品外层还有一层 ZIP。以上校验值针对内层 PathTraceLab-平台.zip。每包内含 10 个安装文件和 manifest.json。开发机上可直接进入 out/desktop 运行已核验的 CI Mac 包。

## 三场景渲染

三张图均使用冻结版本、seed 73、8 线程、MIS 与 SAH，未降噪或作后期处理。单图的 PNG 和元数据保存在 evidence/scenes/，同批原始 PFM 位于开发机 artifacts/showcase-d214332/。构建后在有写权限的目录运行以下命令。

```sh
pt_cli --scene cornell --width 320 --height 320 --spp 192 --max-depth 8 --seed 73 --threads 8 --output cornell.png
pt_cli --scene gallery --width 420 --height 288 --spp 192 --max-depth 8 --seed 73 --threads 8 --output gallery.png
pt_cli --scene lab --width 420 --height 288 --spp 128 --max-depth 6 --seed 73 --threads 8 --output lab.png
```

| Cornell Box | Material Gallery | Sampling & BVH Lab |
|---|---|---|
| ![Cornell Box](evidence/scenes/cornell.png) | ![Material Gallery](evidence/scenes/gallery.png) | ![Sampling and BVH Lab](evidence/scenes/lab.png) |

40 次定量实验的设置、参考图噪声估计、固定 spp 用时和固定时间误差见 [PERFORMANCE](PERFORMANCE.md)。工程限制包括有限路径深度、RGB 工程近似、单次散射 GGX 和非嵌套空气—玻璃界面。

## MT0–MT6 Metal 验证入口

| 层次 | 实际检查与复现 |
|---|---|
| 构建和 CPU | CPU 工作流分别在 macOS、Windows、Linux 执行 headless 回归，macOS 和 Windows 另建 CPU 桌面包。独立 Native Metal 作业检出 PR head，编译 Objective-C++、MSL 和安装树，并核对嵌入版本。[构建](BUILD.md) |
| 真实设备 | `pt_metal_cli --device` 返回设备及能力，缺设备返回 77。设备可用后分别执行 `--probe`、`--geometry-check`、`--film-check`、`--transport-check`。ABI 哨兵、原始/量化 CPU double 对照、解析夹具、实际 GPU 原始 sum/count 和定向失败均由独立检查判定。[MT0](metal-mt0.md) · [MT1](metal-geometry.md) · [MT2](metal-film.md) · [MT3](metal-transport.md) |
| 真实窗口 | `pt_metal_viewer --progressive-test DIR` 对照 drawable 和 CPU 显示函数，`--lifecycle-test DIR` 检查真实控件、旧请求退休及保存边界。托管 CI 的无桌面层与本机原生窗口分开记录。[MT4 记录](metal-viewer.md) |
| 性能与捕获 | 完整 CLI 启动至输出、CPU 编码、trace-only GPU 区间、离屏显示、读回与保存分别计时。固定预算误差使用独立 CPU 高 spp 参考。捕获在单独进程完成。[实验方法](metal-benchmark-method.md) · [捕获与可用工具](metal-profiling.md) |
| 安装与人工 | 在仓库外的中文空格路径启动包，核验 SHA、manifest、三种输出和窗口。用户亲自操作的项目以 Pending 记录。[包验证](metal-package.md) · [验收](USER_ACCEPTANCE.md) |

运行真实设备或窗口命令时，在包根目录使用 `python3 scripts/with_lab_lock.py gpu -- bin/...`。各阶段源码 SHA、CI 与实际执行平台见 [连续交付记录](AUTONOMOUS_PROGRESS.md)。同一份 shader 源码的开发期验证和包内 metallib 执行各自标明来源。
