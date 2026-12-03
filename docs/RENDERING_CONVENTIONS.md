# 渲染约定

右手坐标，+Y 向上，距离用场景单位。相机看向 target，垂直 FOV 用度。Film 左上角为 (0,0)，像素 (x,y) 的中心是 (x+0.5,y+0.5)。主光线使用各自的随机亚像素位置，诊断图与彩色图共享相机。RGB 通道顺序贯穿 Film、PNG、纹理和 PFM。

命中区间为开区间 (tMin,tMax)，位置为 origin+t·direction。主光线与散射光线方向为单位向量，遮挡段以光点附近为 t=1。球外法线与三角形绕序定义几何法线，frontFace 等价于 dot(ray.direction,n)<0。BSDF 的 wo 和 wi 都从着色点指向外部。着色坐标以面向入射侧的法线建立，玻璃用 frontFace 决定介质转换。等 t 时选择图元表中较小的索引。

工作空间采用线性 RGB 和 sRGB 原色的工程近似。三通道代表工程辐亮度。白平衡和光谱响应均未建模。PFM 为 PF、负缩放 -1.0、小端 IEEE binary32、RGB、自底行向上，保留 HDR。显示为曝光乘 2^EV，逐通道 Reinhard 映射 L/(1+L)，再执行一次分段 sRGB OETF 和最近整数 RGB8 量化。PNG 按自顶向下排列并写 sRGB 块；窗口上传同一 RGB8，避免再次编码。

黑色环境用于三个内置场景。漫反射、RGB Schlick F0 金属与理想无色玻璃共用 Sample/Eval/Pdf，所有连续方向密度单位为 sr⁻¹，delta 的抽签概率单独处理。玻璃假设空气与互不相交的闭合物体。发射为单面。max-depth 为最多散射次数；主射线直见发光面在深度零仍可累计。达到上限的反射顶点数写入 JSON。有限截断与 RGB 材料共同限定首版近似。

详细公式及独立检查见源码仓库中的 docs/transport-estimators.md、docs/transport-materials.md 和 docs/geometry-validation.md。

## Metal 的精度与显示

Metal 和 CPU 使用同一像素编号、sampleIndex、dimension 和 seed 的整数混合。CPU 从散列取高 53 位构造 double，GPU 取高 24 位构造小于 1 的 float。两端共享相机、估计器和开放命中区间的语义。Metal 材质、几何、路径权重与 Film 采用 binary32。倒数、交点、临界角与离散抽签的分支差异通过固定输入和配对种子线性 HDR 统计检查。[精度与量化](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-geometry.md) · [输运对照](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-transport.md)

GPU 累积按每像素样本索引升序，计数为 uint32，超过可表示范围的批次会被拒绝。普通窗口使用 drawable 的实际物理像素。显示 shader 从 sum/count 得到均值，执行曝光、Reinhard 和一次 sRGB 编码，写入 BGRA8Unorm。保存的 PFM 保留线性均值，PNG 使用同一曝光，JSON 记录 backend、source_sha、generation、spp 与设置。曝光和暂停保留 Film，改变路径采样输入会重置 Film。[Film 与显示验证](https://github.com/Graham1019/PathTraceLab/blob/feat/mt0-mt6-metal-backend/docs/metal-film.md)
