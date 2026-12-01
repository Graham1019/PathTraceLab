# 架构

pt_core 是 C++20 静态库。Film、相机、场景、解析几何、加速结构、材质与积分器只依赖标准库与系统线程。CPU 的 pt_cli 和 pt_viewer 通过相同的 Renderer 生成 Film。OpenGL 桌面程序有独立的主线程、窗口、GL context 与纹理，光线求交和路径采样均由 CPU worker 完成。Apple 目标 pt_metal 链接 pt_core，复用场景、BVH、设置和文件输出。Objective-C++、Apple 框架与 MSL 位于独立后端目标。

## 从像素到光路

1. 三个整数坐标（pixel、sampleIndex、dimension）与 seed 经过固定的 64 位混合函数产生 [0,1) 样本。每像素行主序编号。维度 0、1 分配给相机抖动。
2. 相机发出归一化世界空间射线。Intersector 对只读图元表提供最近命中、有限区间的遮挡查询。构建阶段封闭几何并生成索引，索引寿命短于场景。
3. radiance 迭代跟踪反射或折射，保存上次非 delta PDF、散射类型、着色点和累计 etaScale。矩形发射体的两个三角形与同一光源登记关联。
4. Film 对每个像素按样本索引升序累加双精度 RGB，记录 64 位计数。导出和窗口预览共享同一显示变换。

## 写入与取消

一个协调线程管理唯一运行中的 generation 和最新的待运行请求。start/cancel 在互斥区替换当前身份，清除已发布快照，并通知旧任务取消。运行中使用该世代私有的 Scene、索引、Film 和固定大小线程池。tile 为 16×16，一个 pass 内每块仅由一个 worker 写入。worker 在 tile 和行边界观察取消。所有 worker 离开 pass 后协调线程才能复制 Film。被替换的世代不能接触下一代 Film。

首个、最终和间隔至少 50 ms 的完整 pass 可以发布。复制后的只读快照在互斥区核对世代后发布，UI 用 shared_ptr 延长读取寿命。上层按 80 ms 上传频率和曝光变化更新纹理。pause 在完整 pass 边界生效。连续 start 仅保留最新待运行请求。退出时通知取消，等待线程池和协调线程结束，再由主线程释放 OpenGL 对象。

## PT0–PT6 冻结时的扩展设计

CPU 首版将 RenderSettings、相机与场景参数、线性 RGB/每像素样本计数、Snapshot，以及 CLI 输出与数学验证作为另一个执行后端的输入和对照面。MT0–MT6 在此基础上实现了以下执行路径。

## 一帧如何进入 Metal

1. `pt_metal_cli` 从配对命令行选项生成 RenderSettings。窗口由 `progressive_viewer.mm` 接受 AppKit 操作，记录最新请求与 drawable 像素尺寸。相机、材质、估计器或分辨率改变时分配新请求号。
2. `scene_gpu.mm` 将场景、相机和 CPU 扁平 BVH 序列化为有固定 stride 的不可变缓冲。主机和 shader 共享 `scene_types.h` 的布局；静态断言和设备读回检查字段偏移、图元索引和数组边界。[数据布局表](metal-geometry.md)
3. 每个 PathFilm 独占私有 float32 线性和、uint32 每像素计数及四个错误计数。传统 MTLCommandQueue 串行执行清零、trace 与显示。每个像素有唯一写者，setBytes 将参数复制到命令，tracked 资源受命令缓冲保留。软件 BVH 与有限深度积分在一次 trace dispatch 中迭代执行。[Film 与采样](metal-film.md) · [材质与估计器](metal-transport.md)
4. 窗口每次最多一个命令在途。fragment 直接读取 sum/count，向 BGRA8Unorm drawable 绘制。主线程待 GPU 完成后核对请求号与尺寸，匹配时呈现并发布 spp。连续编辑合并为最后一次请求；旧任务退休后可以释放旧 Film。[世代、保存与回收](metal-viewer.md)
5. 保存请求绑定 generation、曝光及半开样本区间。单队列 blit 把完成边界复制到独立暂存，CPU 核对实际计数后编码 PNG/PFM/JSON。日常窗口每次完成时读取 16 字节错误状态。退出时回收本窗口在途任务和保存工作。

软件 BVH 与单 kernel 复用已验证的主机树拓扑，并允许同一场景在 brute 与树遍历之间切换比较。评估 wavefront 分队列或硬件求交需要新的工作负载证据，例如长路径产生明显分歧或树遍历占主导，同时需要计入额外队列、压缩与数据搬运成本。现有计时与捕获边界见 [性能实验方法](metal-benchmark-method.md) 和 [Metal profiling](metal-profiling.md)。
