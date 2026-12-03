# 场景与图像来源

三个场景的几何、材质、布局及灯光均在 src/scenes.cpp 中按参数生成。渲染与预览不依赖外部模型、HDRI 或纹理。文档中的场景图片来自本项目 pt_cli，窗口截图来自 pt_viewer 的 GL_BACK 读回。ImGui 使用随库提供的默认字体，许可信息随 Dear ImGui 原文提供。

求交、层次划分、BSDF、采样器、路径积分器与输出实现为本项目编写。算法阅读来源见 geometry-validation.md、transport-materials.md 和 transport-estimators.md。项目独立构建。第三方库授权见 DEPENDENCIES.md 与包内 licenses/。
