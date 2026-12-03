# Metal 扩展 · 用户人工验收

以下各项由使用者亲自操作后记录结果。请填写测试日期、设备、包内 `pt_metal_cli --version` 输出及发现问题时的步骤。当前 Metal 包包含完整的 CLI 和原生窗口。自动运行的结果见[验证入口](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/VALIDATION.md)，请在下表记录自己的操作。

| 状态 | 所需阶段 | 操作 | 预期 |
|---|---|---|---|
| Pending | MT2、MT4、MT6 | 在仓库外的中文空格目录解包并启动 Metal viewer，选择 Cornell，观察固定机位的暗部。 | 界面列出 backend=metal、实际 Metal 设备和采样数。采样增长，间接照明逐渐收敛。 |
| Pending | MT4 | 连续拖动并缩放相机，快速改变方向后停手。 | 每次视角变化重置累积，停止后最后视角持续收敛，旧视角不会覆盖它。 |
| Pending | MT3、MT4 | 在 Gallery 改变 GGX 粗糙度，等数轮采样后只改变曝光。 | 粗糙度变化启动新一代 Film；改变曝光会改变显示亮度，保留当前代的采样。 |
| Pending | MT3、MT4 | 依次切换 Cornell、Gallery、Lab，再在支持的场景切换 BSDF-only、NEE、MIS，观察玻璃与铜球。 | 场景和 estimator 显示与选择一致；玻璃透射和金属反射可辨，切换后重新累积。 |
| Pending | MT4 | 暂停至样本计数稳定，恢复后缩放窗口，再最小化并恢复。 | 暂停后计数保持，恢复后继续增长，恢复的画面清晰，比例和内容对应实际 drawable 尺寸。 |
| Pending | MT2、MT4、MT6 | 渲染中保存两份曝光不同的快照；在同一暂停点保留两份对照。 | PNG 与对应预览亮度一致；同一暂停点的 PFM 保持线性 HDR 值。JSON 给出正确的 scene、generation、spp、backend。 |
| Pending | MT4、MT6 | 使用图形锁启动，在仍采样时关闭窗口，再次用同一命令打开。 | 首次进程退出且释放锁，第二次成功启动，无挂起或残留的 viewer。 |
| Pending | MT0 基线、MT6 最终回归 | 在日常使用的平台，以 `pt_cli` 导出小场景并启动旧 `pt_viewer`（平台有桌面包时）。 | CLI 写出 PNG、PFM 和 JSON；CPU 窗口可渐进显示、拖动并关闭。 |

## MT7 候选复验

旧候选 `23c75d886a9f43f673a134510c621556f2961237` 的八项人工验收由所有者报告为 8/8 PASS。请为 MT7 另存带新包 SHA-256、两个程序版本、日期和设备的记录，重新执行上表八项，再核对以下交互。

| 状态 | 操作 | 预期 |
|---|---|---|
| Pending | 选新 PNG 名，事先只放同名 PFM 或 JSON；分别取消和明确授权。再试多个同名文件。 | 确认框逐个列出实际冲突；取消后原字节保留；授权后导出三件套。 |
| Pending | 在可用的超大显示设备上把窗口调到超过 16,777,216 drawable 像素，保存，再缩回合法尺寸。 | 窗口提示暂停，保留原 Film；保存包含正确 generation/spp；恢复后画面比例正确并继续累积。记录实际屏幕与 drawable 尺寸。 |
