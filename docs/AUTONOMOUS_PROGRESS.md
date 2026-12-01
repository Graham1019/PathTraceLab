# 自主开发记录

除另注，各阶段为同一个功能分支的普通提交，每个检查点用 git log --oneline 查看。用户验收均 Pending，合并由用户决定。

## PT0

空仓库 main 引导，核对 PRIVATE 与默认分支 main。Apple arm64，Apple Clang 21，CMake 4.4.3。cmake --preset debug、cmake --build --preset debug、ctest --preset debug 通过。独立 Python 读取 273×97 PFM 与 PNG 全部通道，覆盖 DEFLATE 块边界。启用桌面依赖的 Release 构建通过。共享 flock 下运行 python3 scripts/validate_viewer.py build/desktop/viewer/pt_viewer artifacts/pt0-window，960×640 逻辑窗口对应 1920×1280 GL 4.1 framebuffer，391 个测试图像素 RGB 全等。证据见 evidence/pt0-window.json。恢复时重跑上述预设和锁内窗口测试，再进入几何阶段。
