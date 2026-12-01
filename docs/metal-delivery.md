# PathTraceLab 原生 Metal 交接

累计 [Draft PR #2](https://github.com/Graham1019/PathTraceLab/pull/2) 依赖 [CPU Draft PR #1](https://github.com/Graham1019/PathTraceLab/pull/1)。冻结 base 是 `e10cd1fdb4818c4aeadfd1a247b2946a5a8b14e8`，开工时 main 为 `a2b83d1ea3846b2cbad74b2842017ba6cbd83e1a`。CPU 历史包源码 `d214332423afad2fcedd60cb4da252de940d7619` 保留原归属。Metal 分支为 `feat/mt0-mt6-metal-backend`。[完整增量](https://github.com/Graham1019/PathTraceLab/compare/feat%2Fpt0-pt6-cpu-pathtracer...feat%2Fmt0-mt6-metal-backend)。

| 门槛 | 实测源码 | 证据 |
|---|---|---|
| MT0 · ABI 和呈现 | `9f6dcc2e5d9d2a51fd22ddbb1634a97eeb7dff65` | [67 条 ABI 与 29 条尾部保护](metal-mt0.md) |
| MT1 · 上传与求交 | `8045769859df35f63be7cfb74adce24441337936` | [414 条射线、独立量化参考、五种首命中视图](metal-geometry.md) |
| MT2 · 线性 Film | `2d65cd6122ab2bddd141b15385f4b5bf01d9cccc` | [解析夹具、原始分批和与计数、独立文件读回](metal-film.md) |
| MT3 · 完整材质 | `ff2495a959657d2e7b4b1d798b88cb51b0f4cc0c` | [144 次配对渲染与定向负例](metal-transport.md) |
| MT4 · 窗口生命周期 | `95bc269442b0752881bebd56ac61f912c5753b41` | [请求合并、过期提交拒绝、不可变保存与退出](metal-viewer.md) |
| MT5 · 捕获、计时及实验 | `af3b194aa10ba14994135c72d30778ac1cc18ac4` | [68 次进程运行及 300 ms 收敛](PERFORMANCE.md) · [真实捕获检查](evidence/metal/mt5/capture-inspection.png) |
| MT6 · 构建与打包 | `1fb97eaba63cff5cf2aa73a1252dedfda9ffd561` | [M5 Pro 仓库外候选回执](evidence/metal/mt6/package-verification.json) · [CI Native Metal](https://github.com/Graham1019/PathTraceLab/actions/runs/46709604730) · [CI CPU 和两份桌面包](https://github.com/Graham1019/PathTraceLab/actions/runs/46709604692) |

在 Mac arm64 解包目录执行以下命令。窗口所有权覆盖整个进程寿命。普通运行无须 Xcode；构建说明在 [BUILD](BUILD.md)。

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --transport-check
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer --lifecycle-test ./window-test
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_cli --scene gallery --spp 32 --width 320 --height 240 --output gallery.png
```

[普通运行原始主窗](evidence/metal/mt6/ordinary-main.png) · [普通运行原始控件](evidence/metal/mt6/ordinary-controls.png) · [普通窗口操作记录](evidence/metal/mt6/ordinary-window.json)。截图未裁剪，只截取本次子进程的两个窗口。Metal 捕获压缩包在开发工作树 `out/metal/Gallery-M5-Pro-af3b194aa10ba14994135c72d30778ac1cc18ac4.gputrace.zip`，834361 字节，SHA-256 `8cca3befb0b4cc81d76f95b60cf7c838c3e796372d948de3f62dd4061952976f`。完整原始性能图像在 `artifacts/mt5-af3b194/mt5-2se709u_/`，数值记录也保存在仓库。[逐轮原始计时](evidence/metal/mt5/rows.jsonl.gz)

M5 Pro 真机完成 compute、数值与桌面回归。托管 Mac 实际提供的虚拟 Metal 设备运行 compute 与导出，CI 的窗口层列为 Not run。Windows x64 和 Ubuntu 的结果来自其原生 hosted runner，Windows 桌面包做构建、CPU 测试和仓库外 CLI smoke；Windows 真人桌面操作及 Linux 图形窗口均未运行。本机用系统公开的 MTLCaptureManager 取得 .gputrace，并核对捕获文件内命令标签、纹理及真实绑定；本机装有 Command Line Tools，Xcode IDE 图形回放待有完整工具的 Mac 检查。硬件 RT、wavefront 和嵌套介质不在这一版的能力范围内。[人工验收的八项操作与预期](metal-acceptance.md)。
