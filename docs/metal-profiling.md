# Metal 计时与捕获

基线 `ff2495a959657d2e7b4b1d798b88cb51b0f4cc0c` 在 Apple M5 Pro、Gallery 展台（CLI 名为 gallery）、MIS、8 spp、最大深度 6 下，每条命令只追踪 1 spp。48×36 的八次提交中，单次 GPU 区间中位数 1.718 ms，CPU 编码开始到完成返回 2.268 ms；640×480 分别是 10.770 与 10.952 ms。由此选择只改变一个量，比较一次提交处理 1 或 4 个连续样本。相机、种子、每像素样本次序和总工作量保持一致。检查 A/B 的 PFM 字节和时间变化；窗口仍以一小批工作约束取消延迟。

`--timings` 输出 trace-only command buffer 的 CPU encode、commit 返回、编码至 wait 返回和设备 GPUStartTime/GPUEndTime。GPU 区间要求命令已经完成、两个时间有限且严格递增。host 的 scene packing、BVH 构建、不可变资源创建/写入、Film 分配与清除、读回及 CPU resolve 分别记录。最终文件保存与外部进程墙钟另计。单独添加 `--profile-display 1` 后，只对离屏 BGRA8Unorm 的全屏显示 pass 计时，记录首帧、两次预热以及 7 次暖样本。此命令无 drawable、VSync 或 present。窗口的实际呈现另用 [生命周期测试](metal-viewer.md) 核验。

GPU 捕获在独立进程启用 Apple 的公开 MTLCaptureManager，以传统命令队列为范围。预建 Film 和显示管线后，捕获一条依次包含 trace、fragment 显示及显式验证读回的 command buffer。随后停止捕获，独立读取线性 Film，再和实际 BGRA 逐像素对照。捕获时的总 GPU 时间包含 instrumentation、显示及拷贝。正式计时在关闭捕获的另一个进程运行。

```sh
MTL_CAPTURE_ENABLED=1 python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli \
  --scene gallery --width 192 --height 128 --spp 4 --max-depth 6 --capture /tmp/gallery-new.gputrace
```

需要安装完整 Xcode 的机器可用 Metal Debugger 打开生成的 .gputrace。研究与布局分别见 [Apple 捕获接口](https://developer.apple.com/documentation/xcode/capturing-a-metal-workload-programmatically)、[GPU 时间戳](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpustarttime) 和 [Metal 调试器](https://developer.apple.com/documentation/xcode/metal-debugger)。
