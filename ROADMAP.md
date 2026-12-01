# CPU 首版路线

| 阶段 | 可验证的增量 |
|---|---|
| PT0 | 线性 Film、PNG/PFM 读回、CLI、可选桌面预览与跨平台 CI |
| PT1 | 确定性采样、几何、Lambert 与 Cornell 间接照明 |
| PT2 | 等数和 binned SAH BVH、数值稳健性与对照 |
| PT3 | 矩形面积光、NEE、双向 MIS 权重与独立参考 |
| PT4 | GGX 金属、理想玻璃与材质展示 |
| PT5 | tile 并行、独立世代、渐进预览与交互 |
| PT6 | 三场景证据、性能与收敛、可移动包与冻结 |

GPU compute 为后续研究方向。本轮验收由用户完成。

PT0–PT6 已在累计分支完成、验证并冻结。阶段提交和恢复入口见 [自主开发记录](docs/AUTONOMOUS_PROGRESS.md)。[验收清单](docs/USER_ACCEPTANCE.md) 等待用户。
