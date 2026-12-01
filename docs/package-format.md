# 可移动运行包

安装树包含 `bin/pt_cli`、`bin/pt_viewer`、README、BUILD、DEPENDENCIES、ASSET_LICENSES、USER_ACCEPTANCE、RENDERING_CONVENTIONS，以及两份第三方许可。Windows 程序使用 `.exe` 后缀。三个场景的几何、材质、面积光和相机随二进制程序提供。

以当前源码构建并安装 Release 后，可运行以下命令。SHA 使用目标 Git 提交的完整 40 位小写值。将目标目录换成一个新建或为空的路径。

```sh
python3 scripts/package.py create STAGE PathTraceLab.zip --sha "$SOURCE_SHA"
python3 scripts/package.py verify PathTraceLab.zip "仓库外/离线 验证" --sha "$SOURCE_SHA"
```

create 在目标平台检查两个 Mach-O arm64 或 PE32+ x64 程序的头部和 `--version` 输出。两个程序须报告相同的预期提交与 Release 配置。随后脚本将指定的安装文件与 `manifest.json` 放入 ZIP，再解出临时副本，复验后才写入指定的归档路径。已有同名归档会保留。ZIP 条目时间、排序和 POSIX 权限固定，以便复核相同安装二进制的包。

manifest 记录平台、指令集、提交、配置、依赖版本及许可、程序化场景、每个安装文件的字节数与 SHA-256。verify 对照预定布局与 manifest 拒绝缺项、多项、重复条目、符号链接以及文件校验失败。解压后在匹配的主机上再次运行两个 `--version`；跨平台只验证结构与字节，输出 `not_run_foreign_host`。两个命令均输出 ZIP 本身的 SHA-256。版本查询先于创建窗口，真实窗口测试另由共享文件锁保护。
