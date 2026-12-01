# 人工验收 · Pending

由使用者在自己的日常环境勾选并填写机器、系统、日期。自动回归记录在仓库 VALIDATION 中。

## 原生 Metal · Pending

将 arm64 包解到仓库外，在包根目录执行以下命令。请将本人的设备、系统、包内版本、操作与结果填写在八项 Metal 验收记录中。清单覆盖三种场景和估计器、相机与材质重置、曝光与暂停、尺寸与最小化、保存边界、关闭重启和 CPU 回归。各项初始状态为 Pending。Metal 包内请打开 `docs/metal-acceptance.md` 填写结果，包的校验步骤见 `docs/metal-package.md`。

```sh
python3 scripts/with_lab_lock.py gpu -- bin/pt_metal_viewer
```

## CPU 桌面与 CLI · Pending

- [ ] 解压本机包，用 bin/pt_viewer 打开 Cornell。拖动图像并滚轮缩放，停止后观察采样数增长、顶灯软阴影和白墙上的红绿色串扰。
- [ ] 切到 Material Gallery，检查中央透明球对背景的折射，以及两侧金属反射的粗糙度差异。拖动铜球粗糙度并检查重新累计。
- [ ] 在 Sampling & BVH Lab 比较低 spp 的 BSDF、NEE、MIS，切换 brute、equal、SAH 并观察收敛。
- [ ] 调整曝光，检查 spp 保留；改 Film 分辨率、重置、暂停/恢复，再最小化/恢复窗口并在采样期间关闭。
- [ ] 保存 PNG/PFM/JSON，从中文或空格目录运行 CLI，并用自己的 HDR 查看器打开 PFM。
- [ ] 有 Windows x64 + OpenGL 4.1 驱动时运行 viewer，记录 HiDPI、输入和呈现结果。

最终合并仍由用户决定。
