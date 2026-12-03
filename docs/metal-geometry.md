# MT1 · 场景快照与首命中

CPU 的 SAH 构建器提供只读的扁平节点和图元次序。打包器逐叶取原始几何与 float 量化几何的边界并集，向外扩一个 binary32 可表示步长，自底向上合并。上传前同时验证索引范围、可达性、叶包含关系、图元唯一性和深度。主机在根深度为 0 的约定下接受最大深度 60，遍历最多保留一个当前节点与每层一个兄弟节点，共 61 个。设备遇到异常会写错误计数，窗口和数值测试在命令完成后检查。

| 绑定 | 记录 | 字节 | 字段偏移 |
|---|---|---:|---|
| 0 | 场景 | 112 | 图元/节点/索引/材质计数 0，灯和栈参数 16，环境 32，eye 48，forward/tanHalfFov 64，right 80，up 96 |
| 1 | 图元 | 64 | a/球半径 0，b 16，c 32，种类/材质 ID 48 |
| 2 | BVH 节点 | 48 | 最小角 0，最大角 16，左/右/起点/叶图元数 32 |
| 3 | 索引 | 4 | 图元 ID 0 |
| 4 | 材质 | 48 | 颜色/粗糙度 0，发射/IOR 16，类型 32 |
| 5 | 矩形灯 | 80 | 原点/面积 0，边 u/v 16/32，外法线 48，图元/材质索引 64 |

除标量索引外，各条记录以 16 字节对齐。射线两组 float4 分别在 w 通道编码开区间的两端，命中记录保存外法线/t、位置、误差、图元/材质/正反面/遮挡。球用稳定的二次根，三角形用沿主轴的剪切和有向边函数，AABB 对平行分量单独处理。完全相等的 t 选择编号更小的图元。GPU 首命中窗口使用像素中心的相机射线和 drawable 物理像素；normal 显示外法线，depth 显示 t/(1+t)，id/material 显示标识颜色，face 显示朝向。

```sh
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_cli --geometry-check
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_viewer --first-hit normal --scene cornell --self-test artifacts/mt1-window
```

数值测试对原场景运行 CPU brute 和 SAH，随后对解码后的 float 几何运行独立的 CPU double 求交，最后与 GPU 两种遍历比较。图元、材质、正反面、遮挡位、ABI 字和尾部哨兵要求相等。普通射线的距离容差为 64 个 float epsilon 乘以距离尺度，位置为 96 个 epsilon 乘以较大尺度，单位法线为 768 个 epsilon。构造的三角形 z=1+2⁻²⁷，沿负 Z 从 z=2 查询到开区间上界 1，原始场景命中；量化后三角形落在端点，两种 packed 参考均应 miss。截断数组、不合法索引、截短 Metal buffer 必须触发指定主机断言。

源码 `8045769859df35f63be7cfb74adce24441337936` 的离线库及安装树已在 M5 Pro 仓库外运行。414 条射线通过，普通 Lab 射线的最大距离绝对误差为 2.59×10⁻⁶，单位法线最大 L2 误差为 1.18×10⁻⁵。5 种视图各对照 549 个 CPU double 参考像素，最大通道误差为 0。normal、id 和 depth 在时间戳为 0 时另外校验了操作系统对本窗口的合成结果；其余两种取得了正呈现时间。完整记录在 `artifacts/ci-8045769/`。[射线数据](evidence/metal/mt1/geometry.json) · [真实窗口](evidence/metal/mt1/mt1-first-hit.png) · [CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46700522829)
