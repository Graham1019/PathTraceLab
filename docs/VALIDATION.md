# 验证

| 检查 | 证据与覆盖 |
|---|---|
| 输出 | tests/film_cli.py 独立解码 PNG 块、CRC、zlib、PFM 全通道、方向与曝光。tests/film_io.cpp 检查失败保存和并发保存的成组一致性 |
| 求交 | tests/geometry.cpp 和 geometry_bvh.cpp，6000 条固定射线与独立解析边界；详见 [geometry-validation](geometry-validation.md) |
| 三种估计器 | [独立积分、发光累计与定向负例](transport-estimators.md)。运行 python3 tests/transport_mutations.py，三个故意错误的实现均应被拒绝 |
| 材质 | [GGX 数值积分、Fresnel 和闭合玻璃](transport-materials.md)，包含 delta 后命中灯、正反界面与临界角 |
| 多线程 | tests/parallel.cpp，逐像素样本索引、顺序、计数，多线程/逆序 tile 位级对照。两个可控发布屏障覆盖过期回写窗口。macOS 核心 ThreadSanitizer 命令见 [BUILD](BUILD.md) |
| 窗口 | [测试方法](viewer.md)、[PT0 字节结果](evidence/pt0-window.json)、[PT5 交互记录](evidence/pt5-window.json)。真实 framebuffer 391 个源像素中心逐通道一致 |
| 安装包 | [格式与复验](package-format.md)。平台各自运行两个二进制版本检查，以及中文空格目录下的三场景 CLI |
| 人工结论 | [验收清单](USER_ACCEPTANCE.md) 全部 Pending |

Release 核心 CI 覆盖 macOS arm64、Windows x64、Ubuntu x64。desktop CI 在 macOS 和 Windows 构建；CI 中的窗口呈现 Not run。本地真实窗口为 macOS。Linux 交付 headless。三平台不承诺浮点图逐字节相同。初版冻结记录与实际包校验值见同目录下的 AUTONOMOUS_PROGRESS 与最终交付记录。
