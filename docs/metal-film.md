# MT2 · GPU Film、采样与显示

每个世代独占 CPU 打包快照、Metal 场景和两块私有 Film 缓冲。一个像素线程按 sampleIndex 升序更新 float32 RGB 和 uint32 计数。单批上限 16 spp；提交前核对首样本与上限，内核再核对实际像素计数。主机在同一传统队列提交清零、采样、显示和显式快照。参数通过 setBytes 复制进命令，保留引用的命令缓冲持有资源，命令完成后才能继续修改这幅 Film。快照复制到单独共享暂存区，完成后才读 CPU，逐像素核对计数和有限值。

主射线使用维度 0、1 的抖动。每次散射预留 8 维，复用 CPU 的 SplitMix64 整数混合，Metal 取高 24 位生成 [0,1) 内的 float。Lambert 采用余弦半球采样，反照率直接乘入吞吐量。正面直见发射和环境 miss 在深度 0 也有贡献。从第四次散射开始执行 Russian roulette。fragment 读取私有 sum/count，先求线性均值，再做 EV、Reinhard 和一次 sRGB 编码，输出 BGRA8Unorm。PNG 复用 CPU 显示函数，PFM 保留线性均值与物理像素方向。

```sh
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_cli --film-check
python3 scripts/with_lab_lock.py gpu -- python3 tests/metal_exports.py build/mac-metal-release/metal/pt_metal_cli
python3 scripts/with_lab_lock.py gpu -- build/mac-metal-release/metal/pt_metal_viewer --progressive-test artifacts/mt2-window
```

CPU 对照包括常量环境 Lambert、正反发射面、零反照率和深度 0 的环境。23×17、7 spp Film 对比一次 7 spp 与 1+2+4 spp 的原始 sum/count，尾像素也检查。Cornell 近地板固定对照按深度 5 减去深度 1 的匹配采样估计间接部分，每侧每深度 8960 路径。与独立 CPU double 比较两侧的 RGB。导出回归独立读 PFM、解 PNG 的行与像素，校验源版本、线性 HDR、方向、显示传递和分批重现性。

MT2 实测源码为 `2d65cd6122ab2bddd141b15385f4b5bf01d9cccc`。同一份 CI Release 包在 M5 Pro 上从仓库外启动，530×290 drawable 在 +0.5 EV 下与 CPU 显示函数逐通道一致。暂停 12 次 timer 检查仍为 8 spp，恢复至 96 spp。该绘制配置有一个在途命令缓冲，GPU Film 占 3074016 字节。CLI 在同目录导出了 63×41、13 spp 的三种格式。[真实 Cornell 窗口](evidence/metal/mt2/mt2-cornell.png) · [窗口记录](evidence/metal/mt2/mt2-progressive.json) · [数值记录](evidence/metal/mt2/film.json) · [CI](https://github.com/Graham1019/PathTraceLab/actions/runs/46701644239)
