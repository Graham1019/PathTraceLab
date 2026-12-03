# 架构

pt_core 是 C++20 静态库。Film、相机、场景、解析几何、加速结构、材质与积分器只依赖标准库与系统线程。pt_cli 和 pt_viewer 通过相同的 Renderer 生成 Film。桌面程序有独立的主线程、窗口、GL context 与纹理。所有光线求交和路径采样均由 CPU worker 完成。

## 从像素到光路

1. 三个整数坐标（pixel、sampleIndex、dimension）与 seed 经过固定的 64 位混合函数产生 [0,1) 样本。每像素行主序编号。维度 0、1 分配给相机抖动。
2. 相机发出归一化世界空间射线。Intersector 对只读图元表提供最近命中、有限区间的遮挡查询。构建阶段封闭几何并生成索引，索引寿命短于场景。
3. radiance 迭代跟踪反射或折射，保存上次非 delta PDF、散射类型、着色点和累计 etaScale。矩形发射体的两个三角形与同一光源登记关联。
4. Film 对每个像素按样本索引升序累加双精度 RGB，记录 64 位计数。导出和窗口预览共享同一显示变换。

## 写入与取消

一个协调线程管理唯一运行中的 generation 和最新的待运行请求。start/cancel 在互斥区替换当前身份，清除已发布快照，并通知旧任务取消。运行中使用该世代私有的 Scene、索引、Film 和固定大小线程池。tile 为 16×16，一个 pass 内每块仅由一个 worker 写入。worker 在 tile 和行边界观察取消。所有 worker 离开 pass 后协调线程才能复制 Film。被替换的世代不能接触下一代 Film。

首个、最终和间隔至少 50 ms 的完整 pass 可以发布。复制后的只读快照在互斥区核对世代后发布，UI 用 shared_ptr 延长读取寿命。上层按 80 ms 上传频率和曝光变化更新纹理。pause 在完整 pass 边界生效。连续 start 仅保留最新待运行请求。退出时通知取消，等待线程池和协调线程结束，再由主线程释放 OpenGL 对象。

## 后续 GPU 扩展接口

RenderSettings、相机与场景参数、线性 RGB/每像素样本计数、Snapshot，以及 CLI 输出与数学验证可作为另一个执行后端的输入和对照面。Metal compute 需要新的紧凑 GPU 场景表示、遍历与命中内核、host/device 生命周期和数值容差验证。当前程序仅实现 CPU 后端。
