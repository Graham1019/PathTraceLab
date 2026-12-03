# MT3 · 光照估计器与材质验证

路径跟踪按 CPU 的散射深度约定循环，矩形光源均匀选择。灯表选择概率是离散 PMF；面上采样密度是 1/area；换算成立体角密度时乘距离平方，除以光源法线处的方向余弦。BSDF 的连续 PDF 是每球面度密度；理想镜面和玻璃的抽签概率属于离散分布。MIS 使用 power heuristic。主射线和 delta 后命中发射面保留能量。玻璃按几何正反面交换空气与玻璃 IOR，透射吞吐乘 eta²，RR 用其累积倒数修正存活概率。

默认 CPU 与 Metal CLI 采用 MIS 和 SAH；同一输入可选择 brute、equal 或 SAH。场景资产仍为程序化构建。金属为单次散射 GGX，极光滑材质采用 delta；玻璃覆盖互不相交的闭合空气—玻璃物体，色散、嵌套介质和体积留待后续研究。调试视图 albedo、normal、depth 与输入相机共享像素采样。参数 --yaw、--pitch 使用弧度，--zoom 为正倍数，--exposure 使用 EV 并保留线性数据。

```sh
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_cli --transport-check
python3 scripts/with_lab_lock.py gpu -- python3 tests/metal_mutations.py build/mac-metal-release/metal/pt_metal_cli
python3 scripts/with_lab_lock.py gpu -- python3 tests/metal_scene_compare.py --cpu build/mac-metal-release/pt_cli --metal build/mac-metal-release/metal/pt_metal_cli --out artifacts/mt3-pairs
```

12 个固定输入对照 CPU double 的方向、f、连续 PDF、权重、delta 和 etaScale。四个种子的三个估计器对照独立双灯面积数值积分。三条定向光路分别检查灯选择 PMF、镜面后可见发射与闭合玻璃的 RR。在临时 shader 中分别制造一个错误，验证程序要求指定断言、数值诊断和退出码同时匹配，并在变体前后运行正常对照。

全图与预选 ROI 使用 32×24、16 spp、深度 6、八个相同输入 seed。每个场景和估计器分别计算线性图像均值及选定区域的 RGB；按配对 seed 报告误差、标准误差、95% 区间与多重比较界限。保留全部 144 次 CPU/Metal 命令及 PFM 路径，固定输出位于本阶段证据清单。

源码 `ff2495a959657d2e7b4b1d798b88cb51b0f4cc0c` 在 M5 Pro 运行全部 144 次渲染，三场景 × 三估计器 × 三个区域 × 三通道的 81 项比较均通过。局部路径分支可能因几何或 BSDF 的 binary32 计算而不同。独立双灯积分、固定输入和变体控制见 [输运数值](evidence/metal/mt3/transport.json)、[三个定向失败](evidence/metal/mt3/mutations.json) 与 [配对比较](evidence/metal/mt3/comparison.json)。每次命令、退出码、输出 SHA-256 及原始 PFM 位于 `artifacts/mt3-ff2495a/pairs/mt3-scenes-4rfst0f_/`。此处采用相同干净源码和 Release 优化模式的本机开发期 shader；包内离线库测试独立归档。
