# 全面修复与最小版本发布执行记录

依据：[完整审计](../audits/2026-12-01-comprehensive-audit.md)。起点 `317fcae3`，远端正式版本 2.2.2；2026-12-02 再次 fetch 后本地提交与 origin/main 一致。候选版本为 2.2.3 / 20203，尚未发布。目标为逐项处理 44 项审计和 6 项精简机会，完成独立复核、回归、产物验证后发布最小 patch，不提升 minor。

用户已授权当前目录、多个 Agent 分工和最终发布。原有 README.md、README.en.md、docs/testing/microphone-startup-recovery.md 修改及 node_modules/resources 未跟踪目录保留，不纳入无关提交。

## 分工与验收责任

| 工作流 | 写入范围 | 审计条目 | 交叉复核 |
| --- | --- | --- | --- |
| root：运行/集成/发布 | AppEnvironment、AppSettings、DictationCoordinator、TextInsertionService、Audio、Updates、CI/Release | F01–F09 核心、F14 策略、F15 验证、F34、F35/F39 集成、F41–F44 | 模型 Agent 复核取消/输入，前端 Agent 复核发布验收 |
| learning_storage | 学习控制器、SQLite/设置持久化、捕获锚点 | F16–F23、F26、F35 数据 | 前端 Agent 复核用户操作和事务一致性 |
| providers_models | Integrations、模型下载/验包、相关测试 | F03/F09 adapter、F10–F15、F24–F25、F27–F33、F35 远端清理、F44 依赖 | 学习 Agent 复核结果与状态，root 检查产物 |
| frontend_acceptance | Features、三语言资源、AppLocalization、UI 测试 | F23/F26/F33/F35 UI、F36–F40 | root 复核真实状态与 UI 反馈 |

共享文件由唯一负责人编辑；CHANGELOG、项目生成、版本、提交和 push 由 root 执行。代码作者不能以自己的单测替代独立复核。各 Agent 反馈文件、接口、测试、证据和未解决边界，不将暂时禁用原有能力当作完整修复。

## 执行台账

状态：待实施 / 实施中 / 待复核 / 已验证 / 条件项。只有源码变更、相应回归、交叉复核和必要产物检查都具备证据，才标已验证。

| ID | 工作项 | 主责任 | 状态 | 证据 |
| --- | --- | --- | --- | --- |
| F01 | 会话所有权与迟到清理 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F02 | PCM 保留与发送解耦 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F03 | 完整/部分结果契约 | root + providers | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F04 | 中断与恢复 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F05 | 停止/退出总预算 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F06 | AX 不确定写入 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F07 | 敏感输入全部出口 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F08 | 剪贴板与目标确认 | root | 待复核 | 隔离音频/输入 29 项及学习/协调器 91 项 XCTest；最新小修待统一重跑 |
| F09 | 长录音与请求限制 | providers + root | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F10 | LLM 完成原因 | providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F11 | 默认模型生命周期 | providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F12 | 单次非连锁替换 | providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F13 | 指令/数据与预算 | providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F14 | 错误/日志边界 | providers + root | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F15 | 自定义地址 fail closed | root + providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F16 | 学习队列阻塞 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F17 | 多记录预算批次 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F18 | 局部纠错证据 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F19 | 原子词库批准 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F20 | 损坏行恢复 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F21 | 显式保存结果 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F22 | SQL 查询与迁移 | learning | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F23 | 捕获观察/手动补救 | learning + frontend | 条件项 | AX 通知、锚点/组合态与手动补救已实现；跨应用矩阵待真机 |
| F24 | ASR 模型/热词/分段 | providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F25 | 远端词表所有权 | providers | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F26 | 指标与词条回退 | learning + frontend | 待复核 | 学习/存储 14 项生产方法 fixture；91 项相关 XCTest；词库回调竞态交叉修复 |
| F27 | Turbo 路径 | providers | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F28 | Release Qwen 运行时 | providers | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F29 | 模型校验与原子替换 | providers | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F30 | 本地服务监听/认证 | providers | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F31 | 服务生命周期/身份 | providers | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F32 | MLX 固定依赖/离线 | providers | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F33 | 进程资源/下载状态 | providers + frontend | 待复核 | 实际权重推理、认证/私有 IPC、打包依赖检查；签名后及最低系统验证未完成 |
| F34 | 音频热路径/VAD | root | 条件项 | 29 项音频/输入测试含 VAD 预算与预热分配；未凭源码推测调整语音阈值 |
| F35 | 隐私/保留/导出 | learning + frontend + root | 待复核 | 代码已实现；对应协议与隐私回归、跨组复核进行中 |
| F36 | 无障碍/布局 | frontend | 条件项 | UI/AppEnvironment 50 项 XCTest；27 张离屏渲染；VoiceOver 真机仍待验证 |
| F37 | 统一语言 | frontend | 待复核 | UI/AppEnvironment 50 项 XCTest；27 张离屏渲染；VoiceOver 真机仍待验证 |
| F38 | 当前草稿测试 | frontend + root | 待复核 | UI/AppEnvironment 50 项 XCTest；27 张离屏渲染；VoiceOver 真机仍待验证 |
| F39 | 可行动持久反馈 | frontend + root | 待复核 | UI/AppEnvironment 50 项 XCTest；27 张离屏渲染；VoiceOver 真机仍待验证 |
| F40 | provider 草稿归属 | frontend + root | 待复核 | UI/AppEnvironment 50 项 XCTest；27 张离屏渲染；VoiceOver 真机仍待验证 |
| F41 | CI/测试隔离/硬件入口 | root | 待复核 | 共用 CI/Intel 门禁、草稿不可变发布 mock 与 Ed25519 篡改回归；远端 CI/签名候选尚未完成 |
| F42 | 共同门禁/不可变发布 | root | 待复核 | 共用 CI/Intel 门禁、草稿不可变发布 mock 与 Ed25519 篡改回归；远端 CI/签名候选尚未完成 |
| F43 | 前进式回退/签名验包 | root | 待复核 | 共用 CI/Intel 门禁、草稿不可变发布 mock 与 Ed25519 篡改回归；远端 CI/签名候选尚未完成 |
| F44 | 签名/依赖/平台矩阵 | root + providers | 条件项 | 共用 CI/Intel 门禁、草稿不可变发布 mock 与 Ed25519 篡改回归；远端 CI/签名候选尚未完成 |

精简项逐一评估：重复历史注释、无入口 warmup、provider 静态能力、等价 timeout gate、无生产调用 HistorySearch、条件性 ScrollerHider。功能修复与安全边界优先；不为行数目标删除必要代码。

| 精简项 | 本轮处置 |
| --- | --- |
| 历史注释 | 随已删除路径去除失效说明；保留解释实际系统约束的事故注释，不做无关全库格式重写。 |
| warmup | 删除 coordinator 入口、provider 协议和无调用的缓存预热分支；实时连接按会话创建。 |
| provider 静态能力 | `ProviderCatalog` 统一整理模型默认值、地址与词表预算；服务商的协议差异保留在适配器。 |
| timeout gate | finish 与处理任务复用可取消的有界等待；退出与 drain 的不同返回/清理语义暂不强行合并。 |
| HistorySearch | 移除无生产调用的辅助函数；查询行为由真实 SQLite 搜索与日期测试覆盖。 |
| ScrollerHider | 保留。尚无 macOS 15/26 实机证据证明只用原生修饰符足够，不能以删行数代替兼容性判断。 |

## 2026-12-02 本地候选验证

- 独立 CLT 完整生产模块编译通过；Xcode 原生 test-host 测试仍交由远端 CI，不代用户接受本机 Xcode 许可。
- UI/应用环境 51 项、学习/存储/会话 92 项、provider/运行时 70 项、音频/输入安全 29 项真实 XCTest 通过，合计 242 项；两个会接触系统 Keychain/通用剪贴板的本地用例不在这组独立 runner 中，完整 CI 仍保留。新改动后的统一复跑及远端结果以 CI 为准。
- 14 项持久化生产方法 fixture、有效/篡改更新包签名、空/失败/跳过 XCTest 门禁及草稿发布回读/不可变 mock 通过。
- 三种本地模型完成公开固定权重与合成英语音频测试，包括隔离 hardened ad-hoc 签名副本；稳定证书签名的实际候选包仍必须单独通过验包。
- 27 张离屏原生渲染覆盖三语和紧凑布局；不能据此勾选真实 VoiceOver、键盘或跨应用编辑器验收。
- SwiftFormat、SwiftLint（0 errors，允许现存 warnings）、ShellCheck、actionlint、版本校验、diff 检查通过。

正式证据：[学习与会话](../testing/2026-12-02-learning-and-session-acceptance.md)、[界面与发布脚本](../testing/2026-12-02-ui-and-release-acceptance.md)、[供应商与本地运行时](../testing/provider-runtime-repair-2026-12-02.md)。准确率收益需要时间分离的真实用户样本；跨应用读取覆盖率和硬件兼容性需要实际使用矩阵，不将合成音频、协议 fixture 或截图写成这些结论。

## 首轮远端 CI 与追补修复

代码候选 `4b796c09` 的 [CI 46697737636](https://github.com/NotWizard/Mouthpiece/actions/runs/46697737636) 中，macOS 15 和 26 各执行 244 项测试、0 失败，并实际报告 `metal-device-available`。lint 首次因未分配到 hosted runner 取消，单独重试后成功。Intel 执行 244 项，242 通过、2 失败、0 跳过，未进入后续 Release 编译；本轮不能被标记为整体通过。

1. 插入取消测试耗时 832 秒，等待图标期间出现 IconServices 连接错误。源码存在主线程同步读取应用图标的系统调用；现改为独立最多两个后台查询，目标名称立即更新，超期或旧目标的结果不会覆盖当前 UI。协调器单测注入空图标解析器，保持原有一秒取消约束，并增加乱序、超期及并发上限回归。没有把整段耗时全部归因于图标服务的线程采样证据。
2. 语音活动门性能测试为 2.162 秒，超过两秒预算。实际录音路径由转换器提供 RMS，旧测试却测量了备用的重复解码路径。测试改为调用生产方式，保留两秒预算，并单独验证有符号小端 PCM 的备用解码。生产音频数学与语音阈值未因此改变，也不将测试测量对象变化宣传为生产提速。本机 Rosetta x86_64、Debug 与 coverage 比较中，旧测试约 1.06 秒，实际门控路径约 0.016 秒；这些数字不替代原生 Intel 结果。
3. 测试清理曾在 SQLite 连接仍打开时删除文件；现先停止使用者并显式关闭连接，再清理目录，新增关闭后的拒绝读写及重开持久性验证。

追补后本地 UI 54、学习/会话 93、音频/输入 30 项通过；供应商/运行时 70 项代码未受此追补影响，合计 247 项本地证据。数据库删除占用文件的警告为零。CI 将 Intel 测试、计数检查和 Release 编译分开，并新增单用例时限；250 个声明用例仅排除独立的 live AX 入口，完整门槛为 249 项。仍须下一轮远端矩阵验证，不因本地结果而提前发布。

## 验证与发布门槛

1. 保持批次学习：正常 50 条一次请求，未改记录只作背景，只有人工纠正支持词条。
2. 确定性回归：原审计 10 个复现变为正确行为；故障注入覆盖取消、慢发送、迟到 AX、部分响应、坏模型与损坏行。
3. 隔离环境：测试不读取真实历史/凭据，不向真实编辑器写入。真机 fixture 和模型测试有单独记录。
4. 交叉审查：每组代码由另一组检查并关闭具体问题；不以“测试绿色”替代代码与产物检查。
5. CI：macOS 15/26、Intel、格式和脚本检查都通过。定时 upstream-smoke 不代替完整 CI。
6. 产物：双架构签名、运行时实际存在且可用、校验和、appcast 签名、版本/build、最低系统版本、隔离启动。
7. 发布：双语说明、CHANGELOG 同提交；tag/Release/下载资产与同一提交一致，先 draft 验证再公开；验证 Homebrew 和更新 feed。

若遇确实需要用户输入的凭据、硬件或证书事项，记录已有证据与具体缺口，继续完成独立工作；不把缺口隐藏为已通过。
