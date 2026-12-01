# 原生 Metal 预览

在 arm64 包内运行 `bin/pt_metal_viewer`。标题栏列出设备、场景、generation、已经完成的 spp、实际像素尺寸和非有限数计数。Render Controls 面板可以切换 Cornell、Gallery、Lab、三种估计器和三种 BVH/遍历方式；Gallery 铜球支持粗糙度编辑。按住鼠标左键拖动轨道相机，滚轮缩放。空格暂停或继续，R 清空累积，S 打开保存对话框。曝光滑块按 EV 调整亮度，保留线性 Film。

## 一帧和一次保存

AppKit 主线程拥有参数、最新请求序号、一个 Film 与一个在途 command buffer。MTKView 提供 drawable 的物理像素尺寸。设置改变只更新请求值，连续输入合并。一次提交将参数复制到 encoder，依次执行 trace、fragment 显示和小型错误计数拷贝。正常预览每像素只由自己的线程写 float32 线性和与 uint32 计数；CPU 仅检查 16 字节状态。只有保存或数值自检发起全图读回。主线程轮询已经完成的提交，在世代与尺寸均匹配时才呈现该 drawable 并发布样本边界。切换时遮住旧内容，等待旧提交退休后重建新 Film。关闭窗口时停止定时器、收回在途任务、等待自己的保存工作。

用户指定文件后，保存请求绑定当时的 generation、曝光和半开样本区间。GPU 结束后，后台作业在同一传统队列按顺序拷贝只读快照。快照复制结束即可继续采样，CPU 单独生成 PNG、PFM 和 JSON。PFM 保留线性 RGB，PNG 对应请求时的曝光。后台任务只引用在读回完成前仍由该 generation 所有的资源。

## 自动复现

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer --lifecycle-test artifacts/lifecycle
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer --progressive-test artifacts/display
```

普通运行加 `--diagnostics` 可查看提交与完成记录。生命周期测试通过真实 AppKit 控件及本窗口的 NSEvent 操作，不注入系统全局事件。它故意延后处理一次已结束的 GPU command buffer，并在此期间连续换场景和相机。检查最新请求发布、过期完成丢弃、粗糙度与曝光行为、采样中保存、最小化、尺寸变化和有在途工作时退出。结果保存在 `mt4-lifecycle.json`，事件保存在 `metal-events.jsonl`。`--progressive-test` 另行检查真实 drawable 与 CPU 显示变换，并取得本窗口的显示证据。用户本人操作另见 [人工验收](metal-acceptance.md)。

源码 `95bc269442b0752881bebd56ac61f912c5753b41` 的正式离线安装树在本机仓库外运行。15 次 trace 提交全部退休，3 次旧提交丢弃；峰值 8,629,536 字节 GPU Film。退出后在途命令、存活 Film 均为 0。真实滚轮事件的 scrollingDeltaY 为 24，独立 PFM 解码测得 HDR 峰值 18.31477，PNG 最大通道误差为 0。[生命周期事件](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/evidence/metal/mt4/lifecycle.json) · [离线编译](https://github.com/Graham1019/PathTraceLab/actions/runs/46704421688)

### 普通启动与后台窗口

普通包验收从解包目录以零参数启动程序。外部 macOS 驱动只查看它自己创建的进程，分别取得主窗和 Render Controls 的 WindowServer 图像，并正常关闭该进程。可以在源码树编译此测试工具后从包外调用。

```sh
python3 scripts/with_lab_lock.py build -- xcrun swiftc tests/metal_ordinary_window.swift -o /tmp/ptlab-window-check
python3 scripts/with_lab_lock.py gpu -- /tmp/ptlab-window-check "/完整安装路径/bin/pt_metal_viewer" "$PWD/artifacts/ordinary"
```

首次 MT6 ZIP 的普通程序从仓库外运行正常，99 spp、1240×760、非有限计数 0。后台启动自检时，AppKit 可能保留其他应用的键盘焦点，曾出现 NSWindow 吞掉合成拖动、或收到零呈现时间但已完成显示。生命周期驱动现在先逐点核实实际 hitTest 落在生产 MTKView，再将鼠标按下、拖动和抬起的 NSEvent 交给其响应方法。窗口校准在截图前后读取本窗口的 PID、可见屏幕与遮挡边界，剔除受覆盖点，再比较至少 100 个未遮挡、低梯度且具有亮度跨度的样点。仍然只截取本进程窗口。申请系统权限不属于验证步骤，机器权限不可用时保留实际失败状态。

显示校准窗口短时位于 Dock 图层之上、菜单栏之下。普通窗口沿用标准层级。M5 Pro 的实际系统截图带 Display P3 配置；在 (24,465)，drawable sRGB (6,185,64) 对应截得 P3 (84,182,81)，8 位截图反向转为 sRGB 得到 (11,185,64)。直接比较这个反向值会产生 5 码误判。校准程序把 sRGB 参考正向转换至 PNG 的实际 ICC 编码并按 2 码门槛对照，另记反向值、ICC 哈希和最差点。失败截图的 400 个平稳点正向最大差为 1。drawable 与 CPU 显示变换之间的 1 码门槛独立保留。
