# MT5 CPU 与 Metal 实验方法

在 Apple Silicon Mac 上使用同一源码提交的 Release `pt_cli`、`pt_metal_cli` 和配套 shader。默认从 Metal 可执行文件旁或安装树的 `share/pathtracelab` 加载已编译的库。专门研究开发模式时，可显式传入 `--development-shader` 以及展开好的单文件 MSL。报告记录实际使用的 shader 及两个可执行文件的 SHA-256。

```sh
python3 scripts/with_lab_lock.py --timeout 1200 benchmark -- \
  python3 scripts/metal_benchmark.py \
  --cpu /absolute/path/to/pt_cli --metal /absolute/path/to/pt_metal_cli \
  --expected-sha "$(git rev-parse HEAD)" --out "$PWD/artifacts/mt5"
```

外层启动器按 host-load、gpu-validation 的顺序持有两把独占文件锁。脚本核对父进程的 benchmark 模式和继承的锁文件描述符。每次运行创建新的证据目录，直接保留成功、失败及受干扰轮次。

## 固定工作量

| 场景 | 像素 | 用途 |
|---|---:|---|
| Lab | 48 × 36 | 快速数值回归、小工作量提交开销 |
| Gallery | 640 × 480 | 数百图元的 SAH、玻璃与 GGX |
| Gallery | 1280 × 720 | 增加相同场景的像素工作量 |

各分辨率保持程序内置相机、零旋转、缩放 1、Gallery 粗糙度 0.27、MIS、SAH、深度 6、8 spp、seed 101。CPU 用 6 个线程进行 double 计算，Metal 在一条队列上进行 float32 软件 BVH 路径采样。一次 path sample 表示一个像素的一条相机路径，数量为宽 × 高 × 实际 spp。PFM 使用线性 RGB binary32，两端同时导出 PNG、PFM、JSON。实验是无窗口渲染，呈现与 VSync 均无参与。

每种场景/模式先启动一个独立进程预热，保留首次进程数据。随后启动三个独立进程轮次，轮换模式顺序，记录全部结果。每个新进程均重建场景、pipeline 和 Film。操作系统文件缓存、Metal 驱动缓存及硬件频率沿用当时系统状态。首次观测不代表清空全机缓存之后的冷启动。每组的中位数使用普通样本中位数，P95 使用最近秩 `ceil(0.95 × N)`。N=3 时 P95 就是三次的最大值。

## 分项计时和批量采样

- CPU/Metal 的端到端比较从 Python 启动 CLI 前计到进程退出，包含启动、全部采样和三份输出落盘。普通比较路径使用相同功能，Metal 每批 4 spp。额外显示实验另行启动。
- CPU 的采样墙钟与 BVH 构建值来自 CPU CLI。Metal 分别报告 pipeline 初始化、CPU packing、CPU BVH 构建、上传、分配、清零、采样循环、显式读回、CPU resolve、文件编码/写入。统一内存上传值包括新建和初始化受跟踪资源的主机耗时。
- 独立 trace 命令只编码一个采样 kernel，`GPUStartTime` 到 `GPUEndTime` 为该命令的 GPU 区间。CPU encode、commit 调用和包含等待完成的墙钟分别保存。每个进程的首个 trace 命令和其余命令分别汇总，同时保留逐命令样本范围。GPU 时间戳缺失时将相应统计的有效样本数记为零。
- A/B 只改变每次 dispatch 的样本批量，分别为 1 和 4。两条路径都执行同样的 8 个样本，逐次比较 PFM SHA-256，同时核对正式路径和显示探针导出的 PFM。汇总 GPU 时间比使用同次试验两组命令遍历全部样本的 GPU 时长之和。批量能改变提交成本与 GPU 执行形态，也会改变取消延迟。
- 显示探针单独传入 `--profile-display 1`。已完成 GPU Film 经同一显示 shader 写入离屏目标，单独记录对应 command-buffer 区间。真实窗口 present、VSync、窗口系统合成耗时需用窗口实验另测。

## 固定时长和环境

48 × 36 Lab 在相同的 300 ms 采样墙钟预算下使用 seed 101、211、307，各自独立执行。CPU 在一个完整图像 pass 后检查截止时间，Metal 在一个 1 spp 命令完成后检查。记录实际完成 spp、实际采样时间、进程耗时以及整图线性 RGB RMSE。参考图由两个独立的 CPU MIS 种子 8419 和 9091 各计算 1024 spp，再逐像素平均。两个参考图之间的 MSE ÷ 4 是参考平均值本身的噪声估计。限时结果仍受调度、整批截止和有限参考噪声影响。

设备及热状态在预热前、预热后、各轮结束和会话结束时读取。脚本每两秒观察进程，记录 PID 和 CPU 使用率。检测到已知图形编辑器/实验窗口、活跃的其他编译进程或持续占用一个 CPU 核心以上的外部进程，会保留数据并以 75 退出。观察到热状态变化、serious 或 critical 时也以 75 退出。监控只观察进程和系统公开的热等级，无法测量芯片温度或发现所有 GPU 工作。有效轮次才生成比较报告。

运行目录中的 `report.md` 提供紧凑的全流程比较表和固定预算结果。`summary.json` 保存有效样本数、中位数、P95、各轮 A/B 和收敛误差。`rows.jsonl` 包含逐进程命令、退出码、参数、计时、文件位置、大小和哈希。`device-history.json`、`process-samples.jsonl` 记录环境，`renders/` 保留实际输出和 stdout/stderr。
