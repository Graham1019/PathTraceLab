# MT2 · GPU Film、采样与显示

每个世代独占 CPU 打包快照、Metal 场景和两块私有 Film 缓冲。一个像素线程按 sampleIndex 升序更新 float32 RGB 和 uint32 计数。MT7 开始，每个 RGB 和还保留跨提交的 Kahan 校正。单批上限 16 spp；提交前核对首样本与上限，内核再核对实际像素计数。主机在同一传统队列提交清零、采样、显示和显式快照。参数通过 setBytes 复制进命令，保留引用的命令缓冲持有资源，命令完成后才能继续修改这幅 Film。快照复制到单独共享暂存区，完成后才读 CPU，逐像素核对计数和有限值。

主射线使用维度 0、1 的抖动。每次散射预留 8 维，复用 CPU 的 SplitMix64 整数混合，Metal 取高 24 位生成 [0,1) 内的 float。Lambert 采用余弦半球采样，反照率直接乘入吞吐量。正面直见发射和环境 miss 在深度 0 也有贡献。从第四次散射开始执行 Russian roulette。fragment 读取私有 sum/count，先求线性均值，再做 EV、Reinhard 和一次 sRGB 编码，输出 BGRA8Unorm。PNG 复用 CPU 显示函数，PFM 保留线性均值与物理像素方向。

```sh
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_cli --film-check
python3 scripts/with_lab_lock.py gpu -- python3 tests/metal_exports.py build/mac-metal-release/metal/pt_metal_cli
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_viewer --progressive-test artifacts/mt2-window
```

CPU 对照包括常量环境 Lambert、正反发射面、零反照率和深度 0 的环境。23×17、7 spp Film 对比一次 7 spp 与 1+2+4 spp 的原始 sum/count，尾像素也检查。Cornell 近地板固定对照按深度 5 减去深度 1 的匹配采样估计间接部分，每侧每深度 8960 路径。与独立 CPU double 比较两侧的 RGB。导出回归独立读 PFM、解 PNG 的行与像素，校验源版本、线性 HDR、方向、显示传递和分批重现性。

MT2 实测源码为 `2d65cd6122ab2bddd141b15385f4b5bf01d9cccc`。同一份 CI Release 包在 M5 Pro 上从仓库外启动，530×290 drawable 在 +0.5 EV 下与 CPU 显示函数逐通道一致。暂停 12 次 timer 检查仍为 8 spp，恢复至 96 spp。该绘制配置有一个在途命令缓冲，GPU Film 占 3074016 字节。CLI 在同目录导出了 63×41、13 spp 的三种格式。[真实 Cornell 窗口](evidence/metal/mt2/mt2-cornell.png) · [窗口记录](evidence/metal/mt2/mt2-progressive.json) · [数值记录](evidence/metal/mt2/film.json) · [CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46701644239)

## MT7 高采样累积

每个像素按固定样本顺序逐通道执行 Kahan 求和。先从本次样本减去上一步舍入误差，计算新的高位和，再把这次加法丢失的低位留给下一样本。离线着色器启用 `-fno-fast-math`，开发源码模式启用 `MTLMathModeSafe`，以保留这三个相减操作的求值顺序。每批结束都写回高位和与校正。显示和快照读取高位和，除以实际计数得到线性均值。高位和已经包含历次补偿，当前校正留给下一次加法。曝光只参与显示变换。新 generation 通过一次 blit 清零整个累积记录与计数。

| 方案 | 精度机制 | 每像素持久字节（含计数） | 运算与代价 |
|---|---|---:|---|
| MT6 普通 float32 | 每次加法直接舍入 | 20 | 每通道 1 次加法。误差会随样本累积 |
| MT7 Kahan | 每通道保存上一次的舍入误差 | 28 | 每通道 4 次加减。两个 packed RGB 占 24 字节，uint32 计数占 4 字节 |
| Neumaier | 根据幅值找回误差，另行累加 | 28（同一 packed 布局） | 每通道多一次幅值选择，读回需合并主和、校正。长序列中独立累加的校正也会舍入 |

本项目的辐亮度样本为非负数。Kahan 在同样大小的持久记录内保持逐样本顺序，主和可直接提供给显示管线。分块求和也能减少单块舍入，但随 CLI batch 改变分块会破坏按样本顺序的确定性；固定内部分块还需跨提交保留未满块和与总和。打包的 RGB 布局将持久 Film 的净增量限制为每像素 8 字节。4 个 uint32 诊断计数对整幅 Film 固定占 16 字节。诊断读回比较 7 spp 与 1+2+4 spp、同种子重复运行的全部 24 字节累积记录以及每像素计数。随着求和算法更新，MT7 与 MT6 之间的 PFM 最低位可能变化。

`pt_metal_cli --film-check` 中的 `accumulation_precision.rows` 直接从当前设备读回三个方案的均值。RGB 通道分别为常量 0.68f、每 1024 次出现一次 65536 的弱光序列（背景 1/256）、首样本为 2²⁴ 后持续 0.5 的序列。探针在 1、7、4097、100 万与 1000 万次处，用样本出现次数和独立 binary64 算术检查均值，也单独记录与十进制 0.68 的相对误差。生产 Kahan 函数与路径追踪内核共用。探针中每条命令至多处理 25 万个样本，命令间读写同一记录并核对计数。探针记录各算法累计 GPU 命令缓冲耗时，设备无时间戳时填 null。它仅测单像素循环与命令开销。实际场景的进程墙钟、路径采样、读回和导出时间应读取同一候选的 MT7 性能复测。CLI 仍接受至 1000 万 spp。
