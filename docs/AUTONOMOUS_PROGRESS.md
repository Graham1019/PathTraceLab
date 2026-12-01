# 自主开发记录

除另注，各阶段为同一个功能分支的普通提交，每个检查点用 git log --oneline 查看。用户验收均 Pending，合并由用户决定。

## PT0

空仓库 main 引导，核对 PRIVATE 与默认分支 main。Apple arm64，Apple Clang 21，CMake 4.4.3。cmake --preset debug、cmake --build --preset debug、ctest --preset debug 通过。独立 Python 读取 273×97 PFM 与 PNG 全部通道，覆盖 DEFLATE 块边界。启用桌面依赖的 Release 构建通过。共享 flock 下运行 python3 scripts/validate_viewer.py build/desktop/viewer/pt_viewer artifacts/pt0-window，960×640 逻辑窗口对应 1920×1280 GL 4.1 framebuffer，391 个测试图像素 RGB 全等。证据见 evidence/pt0-window.json。恢复时重跑上述预设和锁内窗口测试，再进入几何阶段。

## PT1

Debug 三项 CTest 通过。首次 Lambert 常量环境测试发现斜向次级射线在水平面出现假命中，修正三角形平面 t 计算后重跑通过。Release CLI 用 --scene cornell --width 48 --height 48 --spp 64 --seed 7 --max-depth 5 --output artifacts/pt1/cornell.png 生成 BSDF-only 图。8192 样本白地板探针左侧间接 RGB (0.1061,0.0408,0.0276)，右侧 (0.0439,0.0847,0.0378)。恢复时运行 ctest --preset debug -R 'geometry|lambert'。

## PT2

Debug 四项 CTest 通过。build/debug/test_geometry_bvh 用 6000 条固定射线分别比较 closest/any，2123 条射线命中，brute/equal/SAH 图元测试数 2161765/67321/51832；详细边界与栈证明见 geometry-validation.md。恢复时用 ctest --preset debug -R geometry_bvh 重跑，CLI 可用 --accel brute|equal|sah。

## PT3

Debug 五项 CTest 通过。独立面积积分 2.18605，四 seed 的 BSDF/NEE/MIS 均值 2.18829/2.19200/2.18768。三个错误实现分别触发均值断言，命令与数值见 transport-estimators.md。恢复时先运行 ctest --preset debug -R transport，再运行 python3 tests/transport_mutations.py。

## PT4

Debug 六项 CTest 通过。Release 生成 72×54、12 spp 的 gallery（artifacts/pt4/gallery.png）。build/release/test_transport_bsdf 验证双向 Fresnel、临界角、球体两界面和 delta 后命中灯。粗糙度 0.55 的红通道能量采样 0.72725、独立积分 0.72649。三组完整参数、材料近似与场景说明见 transport-materials.md。恢复时用 ctest --preset debug -R transport_bsdf 检查材质。

## PT5

Debug 七项 CTest 通过；build/tsan 中单独的 parallel 测试通过。tests/parallel.cpp 对比逐样本串行枚举、一线程与五线程逆序 tile 的所有 double 像素和计数，阻塞旧 pass 在新 generation 开始后发布，再阻塞新 pass 独立观察空的发布槽。增加非有限主光线/材质参数定位与 GGX 掠射数值用例。

真实窗口回归首轮失败，记录鼠标落点后确认 ImGui 在下一帧消费滚轮事件。补足事件帧后，图像内的拖动/滚轮、侧栏捕获、暂停、继续、曝光、切场景/Film 尺寸、窗口 resize/最小化/恢复与渲染中退出全部通过。命令同 PT0，证据目录为 artifacts/pt5-window；结果见 evidence/pt5-window.json。恢复时先复跑 parallel，再持共享锁重跑 viewer 回归。

## PT6 源码冻结

核对材质更改路径时加入展台铜球粗糙度控制与世代重置回归，参数写入 JSON 可从 CLI 复现。冻结收敛实验脚本、包格式、两个桌面原生构建任务及 Unicode 路径的三场景 smoke。输出改为同目录暂存后串行发布，PFM 溢出与不可变文件的重命名失败均验证保留旧组。构建用本阶段源码提交 SHA 标识，最终仅补充证据与交付文档。恢复时先检查本源码提交的五个 CI 作业，再用 scripts/package.py verify 核对 ZIP。

## 交付与恢复

源码与运行包固定为 d214332423afad2fcedd60cb4da252de940d7619。本节所在提交仅补充文档、参数记录和实际图像。后续文档 HEAD 的 CI 可重新构建并内嵌自己的 SHA；上列包和性能数据始终对应 d2143324。构建制品位于忽略目录和 private Actions，不纳入 Git。

| 阶段 | 分支源码检查点 | 自动验证 | 用户验收 | 合并 |
|---|---|---|---|---|
| PT0 | ef198f1 已推送 | 通过，含 Mac 真实像素 | Pending | 待用户决定 |
| PT1 | 0aebe68 已推送 | 通过，含间接光探针 | Pending | 待用户决定 |
| PT2 | 0708238 已推送 | 通过，含解析与射线对照 | Pending | 待用户决定 |
| PT3 | 1930fa5 已推送 | 通过，含参考均值与三个负例 | Pending | 待用户决定 |
| PT4 | 5a6c717 已推送 | 通过，含界面与能量积分 | Pending | 待用户决定 |
| PT5 | be6f773 已推送 | 通过，含 TSan 与窗口交互 | Pending | 待用户决定 |
| PT6 | d214332 已推送 | 40 次实验、5 个 CI 作业、两个原生包和 Mac 真实窗口通过 | Pending | 待用户决定 |

启动与验收的第一步是解压 VALIDATION 中的对应包，运行 bin/pt_viewer 并打开 USER_ACCEPTANCE。恢复开发则先检出源码冻结点，执行 release 预设和 ctest --preset release，再比对 docs/evidence/ 中的结果。累计 [Draft PR #1](https://github.com/Graham1019/PathTraceLab/pull/1) 指向 main。

## MT0 · Metal 独立扩展

扩展基于 CPU Draft PR #1 的冻结 head `e10cd1fdb4818c4aeadfd1a247b2946a5a8b14e8`。main 核对时为 `a2b83d1ea3846b2cbad74b2842017ba6cbd83e1a`。CPU 首版运行包和实验继续归属 `d214332423afad2fcedd60cb4da252de940d7619`。MT0–MT6 在独立工作树按真实阶段验证推进，用户验收 Pending。

2026-12-02，冻结基线在本机 M5 Pro 48 GB、macOS 26.7.3、Apple Clang 21 的新构建目录中完成 Debug、Release、desktop 三套 CTest，各 9/9。desktop 使用原固定归档的离线源码覆盖。锁内运行 OpenGL 窗口自检，960×640 点、1920×1280 像素、391 个像素的 RGB 最大差为 0。原始记录位于 Metal 工作树 `artifacts/mt0-baseline/`。

MT0 探针使用 67 条有效记录及 29 条尾部哨兵。原生 MTKView 以 drawable 像素分配私有 float4 Film，串行编码 compute 和 render。正式构建从 MSL 2.4 编译随包 metallib。开发诊断可显式传入单一 MSL 源文件。本机 CLT 的 macOS SDK 为 26.5，缺少离线 metal、metallib，标准 Metal 预设已验证会报错。现有 macOS runner 使用进程级 Xcode 16.4 编译离线库。源码检查点的实际 CI 与本机仓库外启动结果另行记录。

### MT0 验证通过

源码 `9f6dcc2e5d9d2a51fd22ddbb1634a97eeb7dff65`。本机 Debug 两次独立启动及仓库外 CI Release 的真实窗口均收到正呈现时间，962×642 的 617604 个 drawable 像素全部匹配期望，最大通道差为 0。ABI 检查逐字核对 67 条结构及 29 条尾部保护记录。此前在命令已完成但呈现回调时间为 0 时，通过操作系统仅截取本进程窗口确认了棋盘，随后显式配置 MTKView 由 command buffer 调度呈现并核验回调。首轮诊断、编译器与实验细节见 [MT0](metal-mt0.md)，复测入口见 [阶段证据](evidence/metal/mt0)。用户验收 Pending，继续 MT1。

## MT1 · 场景上传、GPU 求交与首命中

完整实现位于本节提交。沿用原始 SAH 拓扑，为 float 几何重新保守拟合叶节点；在 host 和设备端分别控制索引与遍历栈边界。开发集成在 M5 Pro 通过 414 条固定射线的 CPU double、量化几何及 GPU brute/SAH 对照。开放端点量化夹具出现预期的唯一分类差异，3 项损坏输入在指定断言处被拒绝。五个真实 Cornell 首命中窗口均通过像素对照。遇到呈现回调时间为零时，自检可用已经获准的仅本窗口截图与同帧 drawable 比较，保留原始时间和合成误差。本机 CPU geometry、geometry_bvh、transport_lambert 均通过。完整命令和容差见 [MT1](metal-geometry.md)。离线 CI 制品按该源码提交复测。用户验收 Pending。

## MT2 · Lambert、渐进 Film 与导出

本节提交引入真实 Metal 路径采样、独立 CLI 和默认渐进窗口。M5 Pro 开发集成通过 7 组 RNG 固定向量、5 个解析场景，23×17 Film 的 1+2+4 spp 与一次 7 spp 的原始 float/uint 字节完全一致。Cornell 左侧间接 RGB 约为 (0.09787,0.03938,0.02935)，右侧为 (0.03675,0.07904,0.03283)，每侧每深度 8960 条路径。独立 PFM/PNG 解码通过，3 次 31×19、11 spp 输出的线性载荷相同。真实窗口在 8 spp 暂停并核对全部像素计数，恢复至 96 spp 后在 +0.5 EV 下逐像素比较 GPU 显示和 CPU 显示变换。原 CPU 输出回归 3/3 通过。[MT2 设计与复现](metal-film.md)。用户验收 Pending。下一阶段接入三种估计器、GGX 和玻璃。

## MT3 · NEE/MIS、GGX 与玻璃

本节提交保存材质和三个估计器实现，含 CPU/Metal 一致的相机与曝光参数。开发集成执行固定 BSDF、独立面积积分和三条定向 GPU 负例：漏掉 delta 发射时期望红通道 2、实得 0；漏掉玻璃 RR 的 etaScale 时期望 2.21607、实得 0。恢复后正常控制组通过。MT2 Film 和分批导出回归通过；程序化标尺两后端导出的 PFM/PNG 字节一致。[MT3 复现](metal-transport.md)。完整三场景配对比较使用干净的源码提交与一致的 CPU/Metal 二进制身份。用户验收 Pending。

## MT4 · 原生交互与世代寿命

本节源码提交保存原生参数面板、轨道相机、请求合并、旧提交丢弃和绑定样本边界的异步保存。[窗口设计与复现](metal-viewer.md)。真实窗口测试在旧 GPU 命令完成而 CPU 尚未消费时连续输入，相机与场景只有最新请求发布；在途 trace 和 live Film 高水位均为 1，退出后均为 0。保存的 802×538、2 spp Gallery PNG/PFM 逐通道对照通过。首次自检的合成滚轮由 NSWindow 转发时未送达目标，诊断记录 yaw、pitch 已变但 zoom 仍为 1；改为把真实 NSEvent 送到应用的 MTKView 滚轮响应方法，确认 24 像素滚动量和 zoom 改变。原 CPU 桌面 CTest 9/9，实际 OpenGL 显示标尺 391 个通道比较点通过。

新增近边数值回归：保持 just-below-0.02 的 host GGX delta 分类；对常量坐标轴精确处理三角形命中点与矩形灯端点，避免射线偏移穿过 8 个 float ULP 的邻近发射体；错误计数饱和保留失败状态。真实设备求交、材质/光输运、暂停恢复及真实窗口校准均通过。用户验收 Pending。MT5 将记录完整导出与 trace-only 两种时间边界，独立运行捕获。

## MT5 · 等工作量计时、收敛与 GPU 捕获

实测代码 `af3b194aa10ba14994135c72d30778ac1cc18ac4`。M5 Pro 的正式离线库完成 68 次进程运行，固定工作量每组 3 次暖运行，另存首轮与 GPU 暖 pass。1280×720 Gallery 的等工作量墙钟配对中位数 CPU/Metal 为 4.635，小尺寸 Lab 为 0.159。batch 1/4 的 PFM 每轮相同；更大单批未带来稳定 GPU 区间缩短。192×128 真实 GPUTraceDocument 含 trace/render/blit 命令和捕获纹理。独立转换同设置 PFM，全部 24,576 像素最大通道误差 0。窗口另行用 WindowServer 取得本窗口 PNG。此机没有完整 Xcode GUI，GPU debugger IDE 回放尚未运行；直接检查捕获文档的证据可复验。用户验收 Pending。[性能](PERFORMANCE.md) · [原生窗口实屏](evidence/metal/mt5/metal-window.png)。

## MT6 · 构建、制品及最终回归入口

本节源码提交冻结打包规则和构建入口。macOS 专用 Debug 和 Release 预设都构建真实 MSL 和原生程序。Release 生成 `metal-build.json` 并把相同提交的 CPU CLI、Metal CLI/viewer、离线 metallib、锁工具和许可说明打入 arm64 ZIP。CPU 桌面原有 ZIP 独立构建，Windows x64 和 macOS arm64 的包分别在各自 runner 做仓库外 CLI 回归。三平台 core 在各自 runner 同时运行 Debug 和 Release CTest。[运行包规范](metal-package.md) · [人工验收](metal-acceptance.md)。最终冻结证据按实际构建提交补记，人工验收 Pending。

### MT6 · 仓库外实测与校准修正

`d67391c42bf73bfe110217a28d7ea3cbbc63a954` 的正式包在独立中文路径通过 CPU、GPU 数值、三场景 PNG/PFM/JSON、144 次多 seed 渲染和无参数普通窗口。三个主程序自报相同 Release SHA。[Native Metal CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46706194229) 完成真实 offline MSL 编译、安装和可移动 ZIP 往返，[CPU CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46706194073) 完成 macOS、Windows、Linux 的 Debug/Release 以及两份原桌面包。普通窗口在 1240×760 像素达到 99 spp，设备 Apple M5 Pro，错误计数 0，退出码 0。

首版冻结包的后台 checker 因键盘焦点不在窗口而提前失败，生命周期驱动中系统也吞掉了合成拖动。按窗口归属、可见性、原生事件命中修正这两项测试，并保留零时间戳回退的独立可见像素要求。对有正呈现时间戳的独立截图验证，另报未遮挡数和窗口表面对照结果。Metal 预设在每次构建时检查 host、shader 和构建输入的脏状态，纯 CPU 预设沿用既有版本机制。正式候选按本节提交重新构建。

### MT6 · 正式候选验证通过

源码 `1fb97eaba63cff5cf2aa73a1252dedfda9ffd561`。M5 Pro 以中文空格仓库外安装目录为 cwd，运行正式编译包：3 个可执行文件身份一致、12 个 MSL 入口及全部安装成员通过验证。ZIP 478274 字节，SHA-256 `4d5782b7cdc2166bf92b19df70a03f17f415efa05a76d7a773470acee402d2af`。三场景各渲染 161×113、16 spp。固定 ABI、几何、Film、材质、分批输出和三条负例通过。617604 个棋盘像素、549 个首命中参考点、153700 个渐进显示像素的最大码差均为 0。真实窗口生命周期维持一个在途提交与一个 Film，丢弃 3 条旧结果，退出时两项均为 0。无参数普通 viewer 的主画面及面板由 WindowServer 以本进程窗口 ID 单独截取，1240×760 的默认 Cornell 标题在截图前后从 98 增至 102 spp，关闭后退出码 0。

本机纯 CPU Debug/Release/原桌面分别运行完整 CTest，均为 9/9；旧 OpenGL 窗口 391 个校准点最大码差为 0。正式性能和捕获使用 `af3b194aa10ba14994135c72d30778ac1cc18ac4`。从该提交至正式候选，路径采样、BVH、材质、Film 精度与 RNG 均相同；变化集中在包收据、窗口验证、文档和测试。[阶段冻结与复现](metal-delivery.md)。此后仅补充交付文档与运行证据；最终 PR 页列出准确 head、对应 CI 及实际发布给审查者的 ZIP 摘要。用户验收全部 Pending。
