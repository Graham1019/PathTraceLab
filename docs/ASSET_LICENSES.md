# 场景与图像来源

三个场景的几何、材质、布局及灯光均在 src/scenes.cpp 中按参数生成。渲染与预览不依赖外部模型、HDRI 或纹理。PT0–PT6 文档中的场景图片来自本项目 pt_cli，窗口截图来自 pt_viewer 的 GL_BACK 读回。ImGui 使用随库提供的默认字体，许可信息随 Dear ImGui 原文提供。

求交、层次划分、BSDF、采样器、路径积分器与输出实现为本项目编写。算法阅读来源见 geometry-validation.md、transport-materials.md 和 transport-estimators.md。项目独立构建。第三方库授权见 DEPENDENCIES.md 与包内 licenses/。

MT0–MT6 的 GPU 数据打包、软件 BVH 遍历、MSL 路径积分、显示着色器和原生窗口均为本项目代码。两个后端共享上述场景，Metal 窗口使用系统 AppKit 控件与字体。MT 系列的图像来自真实 Metal drawable、窗口合成或实际 PFM/PNG 导出。相关阶段标明实际来源和对应源码。[首命中视图](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-geometry.md) · [Cornell 渐进帧](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-film.md) · [捕获记录](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-profiling.md)

Metal 可移动包携带本仓库生成的 metallib；系统框架与系统 libz 由 macOS 提供。原 OpenGL 桌面包单独携带其使用的 GLFW 与 Dear ImGui 许可。算法参考与平台接口说明见 [输运约定](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-transport.md)、[原生窗口](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-viewer.md) 和 [依赖](DEPENDENCIES.md)。
