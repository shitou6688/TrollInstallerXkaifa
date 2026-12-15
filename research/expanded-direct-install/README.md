# 扩展直接安装研究记录

研究日期：2026-12-15。基线：本仓库 `59d570fde6213de2d64b32e26c51149d4aa18440`。
上游固定到 Dopamine `3.0.13`，提交 `5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88`。

## 当前结论

现有间接安装区间已有新的公开 PPL 绕过研究对象。值得做独立适配，但尚未完成移植、编译或目标设备验证，不能宣称“全设备直接安装”。本分支只加入研究资料和只读核对工具，不修改运行时代码、设备路由或发布工作流。

上游宣称支持某设备，不代表本安装器已经适配。PPL 绕过、内核读写、权限处理和 TrollStore 安装必须组成完整且可清理的流程。新方案本身也不会扩大 CoreTrust 漏洞的适用系统范围。

## 设备范围与优先级

| 目标 | 当前正式版 | 研究对象 | 当前验证状态 |
| --- | --- | --- | --- |
| 已支持直接安装的设备/系统 | 保持原流程 | 继续使用原方案 | 本研究不调整 |
| A12/A13，16.6–16.6.1 | 间接 | momentarius | 上游配置及入口已核对；本项目未适配 |
| A14，16.6–16.6.1 | 间接 | Titan | 上游配置及入口已核对；本项目未适配 |
| A15/A16，16.5.1–16.6.1 | 间接 | Titan | 上游配置及入口已核对；本项目未适配 |
| M1/M2，对应受限区间 | 按现有 CPU family 判断 | Titan | 上游 M1→A14、M2→A15 映射已核对；需分别实测 |
| Unknown CPU、其他未核实设备 | 不扩大支持 | 暂无开放计划 | 必须明确识别后再评估 |

范围依据为固定提交中的 [Titan 配置](https://github.com/opa334/Dopamine/blob/5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88/Application/Dopamine/Exploits/Titan/Info.plist)、[momentarius 配置](https://github.com/opa334/Dopamine/blob/5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88/Application/Dopamine/Exploits/momentarius/Info.plist) 和 [CPU 映射](https://github.com/opa334/Dopamine/blob/5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88/Application/Dopamine/Jailbreak/DOExploit.m)。此表仅列当前项目需要扩展的区间，并非照搬上游全部版本范围。

用户现有 16.1 设备可辅助测试兼容代码和界面，不能代替 16.5.1/16.6/16.6.1 实机验收；当前尚无这些目标设备的测试结果。

## 已确认的接口差异

1. `Installer/Installation.swift` 的直接安装函数固定调用 `dmaFail`；`Models/Exploit.swift` 虽有 `PPLBypass` 类型，但没有按芯片和系统选择多个 PPL 后端的机制。仅修改 `Device.supportsDirectInstall` 会把不具备完整能力的设备导入原流程。
2. 当前 `KernelExploit` 使用无参数、返回 Bool 的 C 函数；上游新模块入口接受 flavor 并返回 int，0 表示成功。二者不能直接互换，需要显式适配和失败测试。[Titan 入口](https://github.com/opa334/Dopamine/blob/5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88/Application/Dopamine/Exploits/Titan/Titan.m)
3. 新方案与当前项目都有物理写入回调接口，这是可能复用的连接点；函数签名接近不等于底层初始化、结构布局和生命周期兼容。[当前回调声明](../../TrollInstallerX/Exploitation/libjailbreak/primitives_external.h)
4. momentarius 的辅助代码依赖 `IOSurface_map_withCacheMode` 和 `gPrimitives.krwMinSafeReadSize`，当前底层目录没有这些接口/字段。必须评估依赖差异，不能只复制其入口文件。[上游辅助代码](https://github.com/opa334/Dopamine/blob/5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88/Application/Dopamine/Exploits/momentarius/utils.c)
5. 当前 IOSurface 头文件声明与实现的 `IOSurface_map` 签名存在历史差异（两参数与三参数），现有流程能编译不证明可将该头文件直接用于新模块。先核对实际调用方和编译依赖，研究阶段不改动它。[头文件](../../TrollInstallerX/Exploitation/libjailbreak/primitives_IOSurface.h)、[实现](../../TrollInstallerX/Exploitation/libjailbreak/primitives_IOSurface.m)
6. 现有直接安装中，初始化绕过成功后，后续部分失败分支会提前返回。新增后端前需明确资源所有权和清理顺序，保证部分初始化失败也能收尾，不能直接套用旧的成功路径清理逻辑。

另外，`Device.swift` 中的局部 `isM2` 没有参与路由，并不单独证明存在 M2 路由错误：现有 CPU family 已将对应家族映射到 A15。应通过真实型号、CPU family 和系统构建号联合核对，避免误修。

## 推荐实施顺序及验收条件

### 阶段一：只读能力判断

区分“现有正式支持”“上游研究候选”“本项目已编译”“目标设备已验证”。新候选只显示诊断结果，不触发漏洞、不改变自动路由。未知 CPU 不按最高版本猜测支持。把设备、系统版本、构建号与选择原因写入可复制的测试日志。

### 阶段二：隔离底层依赖

先做一个后端的独立编译检查；建议以 Titan 为第一候选，因为它覆盖 A14–A16 和 M 系列的目标区间，且用户 16.1 设备可能处在其声明范围（仍须先确认型号）。先核对编译和依赖，不据此开放正式支持。

对返回值、初始化、清理和读写接口做明确适配。避免直接替换整套旧 libjailbreak，防止已经稳定的直接安装设备被牵连。引入上游文件时记录原始提交和文件校验值，并保留对应版权与许可文件。

### 阶段三：受控设备验证

先验证诊断结果，再验证新流程；分别记录初始化、清理、安装结果和重启后的状态。不要在失败后无条件原地切换到另一条漏洞链：部分失败可能已改变设备状态，应先判断是否已完整清理，必要时提示重启后再重试。

### 阶段四：按实测名单逐步开放

必须验证：桌面图标正常、TrollStore 首次打开、重启后的持久性恢复、重复安装/已有助手、无可选系统应用、安装资源失败、用户中断后的状态。A12/A13 与 A14–A16 分别验收；M1/M2 单列。只开放已验证组合，继续保留间接方式作为独立选择。

不为本项目安装 Sileo、ElleKit、越狱 bootstrap 或常驻 hook。上游把漏洞阶段与环境部署分开，为这种最小化复用提供结构上的依据，但能否完整拆出仍待编译及实机验证。[上游流程](https://github.com/opa334/Dopamine/blob/5b1d2c1c3bf54dd8e3641d29c60cd3a0c13cde88/Application/Dopamine/Jailbreak/DOJailbreaker.m)

## 已做与未做

- 已做：创建独立研究分支；固定上游版本；核对两个后端的配置、入口、部分依赖、芯片映射；生成来源及文件校验记录；运行只读差异核对。
- 未做：导入漏洞源码、改变路由、执行新漏洞、目标设备测试、宣称安装成功、发布新的 IPA。
- 下一步：确认测试机型号，先补充只读诊断和设备矩阵验证，再决定首个后端的编译适配范围。

运行只读核对：`python research/expanded-direct-install/audit.py`。该命令不联网，不执行设备端代码。
