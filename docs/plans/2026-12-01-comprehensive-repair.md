# 全面修复与最小版本发布执行记录

> 2026-12-04 范围更正：用户已取消全面扩展目标，后续仅保留性能/资源优化和原有功能的体验、正确性修复。2.2.6 已撤回为草稿；失败录音恢复、词库效果观测/逐词核对、额外数据管理界面及连续焦点阻断不再属于实施范围。以下为历史记录，不是继续开发授权。精简后的发行版本为 2.2.3，最终状态以 CHANGELOG 和正式 Release 为准。

依据：[完整审计](../audits/2026-12-01-comprehensive-audit.md)。起点 `317fcae3`，当时远端正式版本 2.2.2；2026-12-02 再次 fetch 后本地提交与 origin/main 一致。v2.2.3因运行器分配取消、v2.2.4因解释器获取失败、v2.2.5因停止超时测试的阶段前提失败，均未产生公开安装包；原标签保持不变。当前已正式发布并安装2.2.6 / 20206。目标为逐项处理 45 项审计和 6 项精简机会，完成独立复核、回归、产物验证后发布最小 patch，不提升 minor。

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

状态：源码已验 / 本地已验 / 产物已验 / 发布已验 / 部分验证 / 实施中 / 追补待验 / 待实机 / 待产物 / 待发布 / 条件项。源码已验仅指已有确定性回归和交叉复核，不代表真实硬件、跨应用、识别质量或已发布。产物/发布已验的范围以对应证据为准。以下更新至 2026-12-04，历史验证段保留其当时数量；新增改动须取得新证据。

| ID | 工作项 | 主责任 | 状态 | 证据 |
| --- | --- | --- | --- | --- |
| F01 | 会话所有权与迟到清理 | root | 源码已验 | 56项协调器测试覆盖旧会话、开始等待和迟到回调；新许可/设置revision路径纳入本地最终回归。 |
| F02 | PCM 保留与发送解耦 | root | 源码已验 | 完整PCM与慢发送回归通过；每块发送及provider内部缓冲发送检查同一会话许可。 |
| F03 | 完整/部分结果契约 | root + providers | 源码已验 | 终止确认、部分结果标记与整段恢复回归通过；真实服务端断连行为仍需账户验收。 |
| F04 | 中断与恢复 | root | 本地已验 | 限时内存重试、目的地选择、预览、保存/复制与同源归因已实现；恢复16项、协调器71项及最终归因追补通过，蓝牙/虚拟设备/拔麦矩阵待真机。 |
| F05 | 停止/退出总预算 | root | 部分验证 | 取消、停止 watchdog、孤儿进程约束已有回归；实际 HAL 阻塞与退出预算待真机。 |
| F06 | AX 不确定写入 | root | 部分验证 | 写入 lease、不确定结果不重试与限并发回归通过；真实编辑器迟到写入待验。 |
| F07 | 敏感输入全部出口 | root | 部分验证 | 动态目标监控、实际HTTP/WS提交、凭据等待、分段和云兜底许可回归通过；通知未抵达及已派发请求不能撤回，真实敏感框矩阵待验。 |
| F08 | 剪贴板与目标确认 | root | 源码已验 | 6项延迟供数/取消/槽位/用户复制回归及独立复核通过；旧剪贴板恢复仍保留，未操作用户通用剪贴板。 |
| F09 | 长录音与请求限制 | providers + root | 部分验证 | 按路由字节限制与分段 fixture 通过；4/10/30 分钟真实语音边界质量待验。 |
| F10 | LLM 完成原因 | providers | 源码已验 | Anthropic/Gemini 完成原因与空/截断/过滤响应回归通过。 |
| F11 | 默认模型生命周期 | providers | 部分验证 | 2026-12-03 官方确认当前默认模型仍支持；真实账户可用性和质量待验。 |
| F12 | 单次非连锁替换 | providers | 源码已验 | 原文单次扫描、重叠/连锁/ASCII 边界与中文回归通过。 |
| F13 | 指令/数据与预算 | providers | 部分验证 | system/data 分离、输入/输出预算和超长响应 fixture 通过；提示词不能构成绝对注入防护。 |
| F14 | 错误/日志边界 | providers + root | 源码已验 | 供应商错误不回显正文，子进程输出有界且环境白名单；协议和运行时回归通过。 |
| F15 | 自定义地址 fail closed | root + providers | 源码已验 | 非法地址拒绝保存与请求，不改写到其他供应商；自定义地址回归通过。 |
| F16 | 学习队列阻塞 | learning | 源码已验 | ready 队头、观察恢复、epoch 拒绝迟到写入回归通过。 |
| F17 | 多记录预算批次 | learning | 源码已验 | 7项packing与单例等待→补上下文回归通过；50条优先整批压缩，超限才拆多条子批，入口拒绝单条。2条只是防退化下限。 |
| F18 | 局部纠错证据 | learning | 源码已验 | 局部编辑、重复词、Unicode 与无关证据拒绝回归通过。 |
| F19 | 原子词库批准 | learning + root | 源码已验 | 手动整表丢更新已真实复现并改为事务内最新增改删意图；5项仓储/应用回归和7项UI覆盖快速输入、同期批准、冲突、过期目标及失败保稿，已纳入当前三平台423项完整CI。 |
| F20 | 损坏行恢复 | learning | 源码已验 | 损坏样本/词条隔离和正常队列继续推进回归通过；删除范围问题单列 F35。 |
| F21 | 显式保存结果 | learning | 源码已验 | 已删除、原文不符、partial 历史拒绝保存纠正，失败不会返回假成功。 |
| F22 | SQL 查询与迁移 | learning | 源码已验 | SQL 分页/聚合、迁移一次性、筛选 generation 与关闭/重开持久性回归通过。 |
| F23 | 捕获观察/手动补救 | learning + frontend | 部分验证 | 2026-12-03 一次性原生 NSTextView 完整插入/纠正/捕获通过，1 test/0失败/0跳过/0模型调用；浏览器/Electron/终端矩阵待验。 |
| F24 | ASR 模型/热词/分段 | providers | 部分验证 | turn ID、热词预算与模型字段 fixture 通过；各账户实际请求和长音频声学效果待验。 |
| F25 | 远端词表所有权 | learning + root + frontend | 本地已验 | A同步中提交B/C的真实服务fixture由只有A修复为A→C；9项同步回归及3项应用集成通过，覆盖旧录音、取消actor调用、模型/凭据/本地与云主路径切换。多设备真实服务端收敛仍待验。 |
| F26 | 指标与词条回退 | learning + frontend | 本地已验 | 请求快照、事件、留出/分母、真实SQLite复核链、清理和schema4迁移通过；47项数据/指标子集与独立红绿反例留证。恢复按实际无整理路径分组；指标不能证明真实WER/CER改善。 |
| F27 | Turbo 路径 | providers | 部分验证 | 生产安装器下载与运行判定一致；2.2.6正式安装包内签名组件复用已验缓存，唯一一次Turbo识别及认证/退出检查通过。当前macOS27.2.1已验，macOS15 Turbo与App完整选择流程仍未实测。 |
| F28 | Release Qwen 运行时 | providers | 产物已验 | 2.2.6实际签名包在macOS26与最低macOS15的ARM runner均完成Qwen离线认证识别，公开资产与已验候选一致。 |
| F29 | 模型校验与原子替换 | providers | 本地已验 | 固定哈希、分片完整性、安全解包与原子替换回归及正式候选包验收通过；真实64MiB HFS+卷中生产容量读取处理ImportantUsage=0并回退filesystem free，安装明确拒绝、零HTTP/零模型文件。该补验不操作签名App UI或填满系统盘。 |
| F30 | 本地服务监听/认证 | providers | 产物已验 | 正式包及最低系统实际执行Whisper认证/Origin拒绝、Parakeet私有IPC，ARM另执行Qwen认证/Origin与离线识别；双架构公开资产已回读。 |
| F31 | 服务生命周期/身份 | providers | 本地已验 | 原定四项组件契约均补有真实进程证据：并发唯一服务、跳过占用端口、stopAll后真实晚健康响应不复活、同PID错误start拒绝/真实start阳性清理。使用69源匹配DEBUG模块强制实际签名/路径检查及公开包原始签名Whisper，不冒称正式Release父App或macOS15故障流程。 |
| F32 | MLX 固定依赖/离线 | providers | 产物已验 | CPython3.12.16冻结体经污染环境反例、12项HTTP和依赖验证；正式ARM包的40个运行时Mach-O依赖闭合，在macOS26/15均实际完成离线识别。 |
| F33 | 进程资源/下载状态 | providers + frontend | 部分验证 | Range断点续传/取消通过；三种缓存模型各20次新进程启动/内存基线保留慢样本与RSS/footprint差异。正式包和最低系统已验，实际App端到端p95仍待测；见[实测记录](../testing/2026-12-04-runtime-measurement.md)。 |
| F34 | 音频热路径/VAD | root | 条件项 | 生产 RMS 路径通过既有两秒预算；未凭微基准修改语音阈值，弱音/设备矩阵待真机。 |
| F35 | 隐私/保留/导出 | migration_cleanup + frontend + root | 本地已验 | 损坏/不可读账本4个真实反例修复后保留原件、拒新上传、可恢复重试；6项重试状态仓储回归覆盖清理与epoch失败顺序。旧客户端空WAL/SHM及远端未知ID边界仍保留。 |
| F36 | 无障碍/布局 | frontend | 部分验证 | dirty拼写阻止全部收录，失败保稿与分页等7项真实隐藏控件回归通过，三语布局已查看；原可见Sheet、VoiceOver、完整Tab与跨应用仍待实机。 |
| F37 | 统一语言 | frontend | 源码已验 | typed error/key随uiLanguage重译、清空不复活；三语资源与新增界面回归通过。 |
| F38 | 当前草稿测试 | frontend + root | 源码已验 | 提示词预览使用当前 draft，取消不覆盖已保存设置；回归通过。 |
| F39 | 可行动持久反馈 | frontend + root | 本地已验 | 分析独立撤权并保留采集，持久化3次自动预算/错误分类/人工恢复，坏预算仅暂停分析；11项学习专项及三语反馈通过。 |
| F40 | provider 草稿归属 | frontend + root | 源码已验 | provider 所属草稿/model 记忆、异步加载和切换回归通过。 |
| F41 | CI/测试隔离/硬件入口 | root | 源码已验 | bdb44b04完整CI三平台各423/423及Intel Release编译通过，Qwen前置冻结/依赖和静态检查通过；v2.2.6正式验证的三平台再次各423/423。停止超时测试以真实请求屏障和DEBUG时钟修正，正式120秒预算不变；live AX仍为独立入口。 |
| F42 | 共同门禁/不可变发布 | root | 发布已验 | v2.2.6正式流水线全部成功；9项公开资产、双appcast公钥验签/latest地址与Homebrew回读通过。v2.2.3/4/5标签保留；旧Electron完整下载的hex兼容已查证，缓存优化留待后续常规发布。 |
| F43 | 前进式回退/签名验包 | root | 部分验证 | 归档公钥真实 Ed25519 验证与篡改回归通过；A→B→更高 build 回退链待实包演练。 |
| F44 | 签名/依赖/平台矩阵 | root + providers | 产物已验 | 稳定自签名双架构包、macOS26/15启动与模型推理通过，未声称Apple公证；本机正式升级、实际进程、权限与私有数据核对完成，真实自动更新/回退链仍归F43。 |
| F45 | Sparkle 安装器补丁 | root | 部分验证 | 2.9.6固定来源及正式包签名/架构/最低系统声明通过，公开包独立公钥验签通过；新App实际检查更新显示2.2.6为最新。完整升级与回退链仍归F43，不以公钥验包替代。 |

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

## 2026-12-03 首个候选追补验证

- 远端重新 fetch 后基线仍为 `fcd039f0`，ahead/behind 为 0/0。未发布的 v2.2.3 标签不移动；其发布运行第5次 attempt 已 completed/cancelled，没有公开新产物。当前代码准备 2.2.4 / 20204，本机正式 App 仍为 2.2.2 / 20202。
- 本机 macOS 27.2.1 / arm64、CLT Swift 6.4.2 完整生产模块编译通过。UI/输入72、学习/存储/协调器126、provider/运行时75、音频/输入30项通过；其中输入安全3项在两组重复，合计300项不同隔离用例。两个真实系统Keychain/通用剪贴板用例保留在完整CI，不在本地隔离runner执行。
- 一次性原生NSTextView实际完成插入、修改、捕获与保存：1项/0失败/0跳过，无单条LLM调用。最终收尾回归曾实际发现ready=false，修复为只结束指定已存稳定记录后重新通过；不能用中间失败记录宣称成功。浏览器/Electron/终端和IME不由此自动通过。
- 数据版本3的0/1/2事务迁移、失败回滚、资格SQL与Swift一致、旧客户端拒绝新库、定向收尾等14项真实存储源码fixture通过。旧版不能直接打开新库，安装前需保存仅本机的升级前备份；本轮尚未接触或迁移用户真实数据库。
- SwiftLint 0 errors（82 warnings按既有策略允许）；SwiftFormat 0/80需改；ShellCheck、actionlint、版本与diff检查通过。测试门槛同步到302，不能以定时上游smoke替代完整矩阵。
- 有效界面证据以[界面验收增量](../testing/2026-12-02-ui-and-release-acceptance.md)为准：33张离屏图之外，真实英文860×640窗口及底部滚动已验证。第一张生产顶部黑图作废，重新采集并实际查看；截图命令exit0本身不构成验收。
- 本轮继续按45项审计和6项精简跟踪，不称“完美”或“整体完成”。F04的无兜底录音重试入口、F26的版本化效果衡量仍有实现工作；F23/F34/F36与正式签名/最低系统/安装更新存在实机或产物验收。当前提交不能凭源测试直接宣布发布成功。

日志位于 `artifacts/repair-2026-12-03/`：`compile-release-candidate.log`、`ui-input-release-candidate.log`、`learning-final-frozen.log`、`provider-final-v3.log`、`audio-safety.log`、`live-correction-final-frozen.log`、`sparkle-signature-check.log`、`swiftlint-final.json`。二进制、模型、fixture数据库和测试生成密钥不纳入Git；一次性签名私钥已删除。

## 2026-12-03 远端候选反馈与容量追补

`2f78e882` 的 [CI 46935601069](https://github.com/NotWizard/Mouthpiece/actions/runs/46935601069) 中，macOS15与Intel各302/302通过、0跳过，Intel独立Release编译与lint也成功；macOS26执行302项，一个模型操作串行化用例的两个断言失败，整体不能标绿。

该用例没有进入下载fixture，同期Foundation容量服务记录INVALID VOLUME；旧测试丢弃install.result，不能据此确认具体安装早退错误。追补把容量边界注入测试，下载由entered/release门闩控制，明确断言重叠操作拒绝、坏测试包以invalidDownload结束和锁释放。生产保留正值容量判断；重要用途容量不可得或为零时查询文件系统后备，真实不足和零值仍阻止下载，没有移除空间门禁。[Apple容量说明](https://developer.apple.com/documentation/foundation/checking-volume-storage-capacity)、[systemFreeSize](https://developer.apple.com/documentation/foundation/fileattributekey/systemfreesize)。

追补完整模块编译、80项provider/运行时XCTest及独立6项容量/串行化XCTest通过；其它未变化代码沿用上述72/126/30本地证据，合计305项不同隔离用例，另有1项真实native AX。当前完整CI门槛307。发布下载另限定为Mouthpiece-*包artifact，避免测试摘要/coverage进入公开Release；仍保留签名与最低系统等全部门禁。新提交须重新通过远端矩阵；没有新tag、发布或本机替换。

## 完整源码CI通过与后续范围

代码提交`32b93d2984b5833cf38cb1d5f68b59dee4511723`的[CI 46940036329](https://github.com/NotWizard/Mouthpiece/actions/runs/46940036329)已completed/success：macOS26、macOS15、Intel各307/307，failed/skipped/expected均为0；Intel独立Release编译和lint成功。日志已回读保存于`artifacts/repair-2026-12-03/ci-*-46940036329.log`。计划任务专用upstream-smoke在此次push跳过，不冒充执行过的验证。

F04与F26的最小数据结构、生命周期、指标分母、隐私边界和分阶段验收已补充到[完整审计的待实施规格](../audits/2026-12-01-comprehensive-audit.md)。两项仍未实施；其余实机/产物条件也按台账保留，因此整体目标继续进行，不宣布全部完成。下一批先实现失败录音的受控恢复及可追溯效果观测，再完成签名双架构产物、最低系统、安装/更新与真实输入场景验证。v2.2.3标签保持不变，v2.2.4仍是候选版本，正式App仍为2.2.2。


## 2026-12-03 恢复与词库观测实施中

F04/F26 已进入实现与联调，详见[本轮验收记录](../testing/2026-12-03-recovery-and-learning-metrics.md)。首轮完整编译、90项服务商/运行时、16项恢复专项和71项协调器隔离回归通过；这些集合存在包含关系，不相加冒充独立数量。尚有后续指标/界面修改，待最终冻结重编和完整矩阵验证；目前不打标签、不声称签名或本机安装完成。


## 2026-12-03 本轮本地冻结验收

F04/F26已完成本地整合。学习/存储161、供应商/归因91、UI82、音频/输入30项分别通过；去重后361个普通本地用例，另有1个独立原生AX。恢复16、存储47是上述集合子集。最终配置追补重跑恢复/供应商相关集合，完整模块重编后无较新的生产源码。UI还有21张状态图和2个真实弹窗证据。完整CI门槛363，等待本轮提交；无新标签、公开产物或本机替换。详细反例、规模测试和旧客户端空WAL/SHM边界见[本轮验收](../testing/2026-12-03-recovery-and-learning-metrics.md)。

## 2026-12-04 同步、清理和键盘追补

`65719ab3` 的完整源码 [CI 47137430914](https://github.com/NotWizard/Mouthpiece/actions/runs/47137430914) 已通过三个平台各 363 项。再次交叉复核发现并修复 F25 最新目标丢失、F35 删除队列无界/重复、F36 只读文本区吞回车；没有据此增加新的审计编号或重启整套架构设计。

本地完整生产模块重编成功，服务商/运行时/隐私 109 项、UI/应用集成 91 项、学习/存储/协调器 161 项通过。音频/输入源码未变，保留上一轮 30 项证据；其中 3 项与 UI 重叠，共 388 项不同普通本地用例。最新 F25 取消入口守卫后重编并复跑前两组；本地主路径不上传 FunASR 资源的路由追补另重编并复跑 UI/应用集成。切回已就绪账户的缓存追补最终重编并复跑 109 项 provider 集合。学习集合所测代码未改。完整 CI 门槛 390，独立 live AX 不在其中。详细日志与边界见[追补验收记录](../testing/2026-12-03-recovery-and-learning-metrics.md)。

后续按用户已明确的“常规 Release 后本机先试用”推进：当前提交完整 CI → 同一候选签名产物/最低系统验证与发布回读 → 升级前一致性备份、安装和实际运行版本回读。复核 Sheet、跨应用输入及其他实机条件在合适的前台时段继续验收，原有要求不删除、不标为已通过；发布本身不代表这份完整优化目标已经完成。真实识别收益随后用独立个人样本观察，不提前宣称提高准确率。仍沿用 `2.2.4 / 20204`，不移动 `v2.2.3` 标签，不升级 minor。

## 2026-12-04 完整矩阵通过与发布准备

`2fa870c840504b0b1bbbf4c0ab93da5129b7d49b` 的 [CI 47160924120](https://github.com/NotWizard/Mouthpiece/actions/runs/47160924120) 已 completed/success，三个平台分别 390/390，failed/skipped/expected 全为 0；Intel Release 编译与 lint 成功。日志已逐个回读，位于 `artifacts/repair-2026-12-04/ci-*-47160924120.log`。定时 upstream-smoke 按 push 条件跳过，不计入本次执行证据。

发布元数据整理为 `2.2.4 / 20204`，CHANGELOG 标明 2.2.3 仅为未公开候选且标签不移动。本机正式包仍为 2.2.2，指定证书验证通过，实际进程来自预期安装路径；更新公钥与当前源码一致。正式新包、发布回读、备份与安装仍须流水线及后续操作给出证据，不能提前宣布完成。

## 2026-12-04 打包解释器追补

v2.2.4 的 Release 47165273120 三平台验证各390项通过，两个构建在 setup-python 获取3.12.13时失败，未签名/发布。原标签保留；当前2.2.5候选改用固定且双架构验哈希的CPython3.12.16分发，并补齐Qwen请求Origin保护与准确模型大小。新解释器安装进入源码CI，提前覆盖发布依赖。详见[解释器与Turbo验收](../testing/2026-12-04-python-packaging-and-turbo.md)。

## 2026-12-04 当前方案续审

用户要求继续全面分析并给出逐项解决方案。本轮基于已推送的 `82627ee3`，保留原有45项编号与6项精简，不重新启动架构重写。三个方向完成只读交叉复核，root另查询Typeless、Wispr Flow、Superwhisper、Apple与Google一手资料；新增当前方案总览、竞品适用边界、6项残余规格与2项已有数据展示机会，均记录在[完整审计](../audits/2026-12-01-comprehensive-audit.md)。

当前候选CI为[47183036792](https://github.com/NotWizard/Mouthpiece/actions/runs/47183036792)，最终状态须单独回读。该提交即使绿色，也不能关闭本轮新发现；先以失败反例验证并修复词库操作、批量草稿、学习许可、损坏待删账本和解释器隔离，补齐有界重试，再跑新提交完整矩阵。2.2.5尚未打tag，版本保持不变；v2.2.3/v2.2.4原标签保持不变。源码风险不能交给用户长期试用发现；真实输入兼容性、设备和质量效果按原矩阵在后续试用中取证。

## 2026-12-04 残余方案实施与冻结

上述六项已完成本地实施，见[本批验收记录](../testing/2026-12-04-learning-residuals.md)。旧词库覆盖、真实UI失败保稿/批量草稿、损坏账本和污染Python环境均有实际失败证据；独立复核另发现本批清理语句的epoch顺序问题，已用拒删metadata的trigger红绿回归修复。新增33项XCTest，完整普通用例门槛423，live AX另行执行。源CI增补Qwen冻结检查，不下载模型；正式签后推理仍保留。

47183036792已终止：Intel与lint成功，ARM两个job的runner_name为空，annotation为hosted容量不足且多次未取得runner。它不证明本批通过，也不作为本批代码失败。下一步提交当前修复、回读完整新CI，再按原授权推进最小patch正式发布与本机安装；未满足的真实输入、硬件和效果条件继续保留。

`5442dd2c` 已推送。其CI `47202355336` 的macOS15完成423项，仅1个UI等待断言失败；测试将数据库缓存更新误作实际编辑框清空完成。追补仅等待真实界面结果，仍保持原断言/两秒时限；7项本地UI和10次目标流程重复通过。另将Qwen预先冻结改为每个非tag macOS26源码候选执行，避免失败运行之后的仅测试提交漏掉先前未跑的运行时检查。生产Swift与423门槛保持不变，发布前仍须新提交完整矩阵。

47202355336最终failure：Intel423/423且Release编译通过；macOS26和lint均因hosted容量未分配而取消。分别保留测试失败与基础设施取消的证据，新追补提交继续走全部门禁。

## 2026-12-04 运行时CI入口与发布资源追补

`8135ddd3` 的CI `47205469845` 第一轮macOS15和Intel均423/423、无失败或跳过，Intel Release编译通过；macOS26/lint因hosted容量取消。仅重试未完成项后lint成功，macOS26在Qwen前置构建报Permission denied，尚未执行模型构建和Swift测试。Git记录该辅助脚本为0644，正式下载链原本使用Bash；CI入口已统一显式Bash，不修改权限掩盖差异。

发布阶段另仅将publish任务改到Intel，保留ARM测试、构建、最低系统及全部needs/验签/回读步骤。固定Sparkle归档及工具切片已核对，三个工具以Rosetta执行Intel切片的help成功；实际公钥验包程序的Intel版本接受有效签名并拒绝篡改。这里不冒称Intel hosted发布已成功。lint现有Homebrew安装路径缺Intel bottle支持证据，保持原runner。证据为 `artifacts/repair-2026-12-04/publish-runner-evidence.json`、`publish-tools-intel-execution.json` 和 `residual-fixes/publish-intel/verification.json`。

## 2.2.5 最终源码验收与发布准备

提交 `7730601e050686960d3444abc93a59b55a7a3292` 的[CI47210471231](https://github.com/NotWizard/Mouthpiece/actions/runs/47210471231)已completed/success。macOS15、macOS26、Intel各423/423，failed/skipped/expected均为0；Intel Release编译、lint/format/ShellCheck通过。macOS26实际执行固定解释器首装、12项真实无模型HTTP边界、完整Qwen冻结、27MachO依赖与最低系统声明检查。日志已回读保存在 `artifacts/repair-2026-12-04/residual-fixes/ci-*-47210471231.log`；定时upstream-smoke按条件跳过，未计为执行。

发布元数据整理为2.2.5/20205，仅更新CHANGELOG及验收记录，保持Native、scripts、工作流及项目配置与上述CI提交一致；旧v2.2.3/v2.2.4标签不移动。接下来由正常标签流水线再次验证、双架构签名构建、最低系统验包、草稿资产回读后公开发布。本机仍为2.2.2，备份、安装、实际运行及后续实机条件尚未完成，不以源码CI代替。

## 2.2.5 正式验证反馈与2.2.6追补

v2.2.5固定在 `5fdf39b420bf4c3a20fb1106899e47c8df3c8ac9`，Release `47212302989` 已终止failure；ARM两平台通过，Intel的423项中仅 `testStopDeadlineRetainsRecognizedTextWithoutInsertionOrDuplicates` 未见processing断言失败，构建/签名/发布均未执行。隔离测试副本在finalizing目标读取处加入一次150ms延迟，稳定复现两种历史设置都在进入LLM之前合法超时：HTTP请求为0，processing断言红，其余原文/partial保留、无插入、无重复、无completed断言均通过。该反例证明测试前提缺失，不把它冒称为当次Intel的唯一确切时序。

当前按最小补丁2.2.6修正测试：生产保留120秒和原Task.sleep；DEBUG接入可控等待，测试确认真实模拟HTTP入口与processing后触发同一watchdog，释放迟到响应后再核对原断言。保持旧标签不动，不因一次偶然重跑绿色忽略已经确认的测试前提问题。

该修正完成独立交叉复核，本地最终71项协调器通过，目标另重复20次及同150ms反例转绿；69文件生产模块的DEBUG与Intel优化Release编译通过，Release无测试时钟符号。静态检查无错误，完整423项门槛不变。详细证据和取消后回调的验证边界见[追补验收](../testing/2026-12-04-learning-residuals.md)。后续继续新提交完整CI及正式签名、最低系统、资产回读，未据此宣布发布或安装成功。


## 2.2.6 源码门禁完成

`bdb44b04c46f4e31b1579c017f20f425c5651786` 的 [CI 47218441196](https://github.com/NotWizard/Mouthpiece/actions/runs/47218441196) 已 completed/success。macOS15、macOS26、Intel各423/423，failed/skipped/expected均为0；Intel Release编译、静态检查及Qwen真实冻结/依赖检查通过。原停止超时用例在Intel实际通过。日志位于 `.build/stop-deadline-fix/ci-{macos15,macos26,intel,lint}-47218441196.log`，另保留本地重复、延迟反例与交叉复核证据。发布准备只整理CHANGELOG及验收文档，Native、测试、脚本、工作流和项目配置保持该已验提交一致。

按2.2.6/20206进入常规Release，旧标签保持不变。此处仅确认源码门禁，不表示正式签名、最低系统、公开资产或本机安装已完成。

## 2.2.6 正式流水线的容量重试

标签固定于 `5a0b29276e6453c85c69a7e4e7188d78fdc8d843`。Release `47220512917` 第一次attempt的macOS15、macOS26、Intel均423/423，failed/skipped/expected为0，Intel Release编译成功；lint未获得runner而被平台取消，官方annotation明确macOS ARM容量不足。构建、最低系统和发布因此未执行，没有签名产物或本机替换。日志在 `.build/stop-deadline-fix/release-{macos15,macos26,intel}-47220512917.log`，容量诊断在同目录 `release-lint-attempt1-annotations.json`。

已对同一运行执行仅未完成任务重试；第二次attempt保留上述成功验证，等待lint及下游产物门禁。未移动标签、未减少测试或签名要求；后续实际状态以流水线回读为准。

## 2.2.6 正式交付完成与试用边界

第二次attempt已全部success。[正式发布与安装验收](../testing/2026-12-04-release-and-install.md)记录签名双架构、macOS15实际推理、九项公开资产、更新公钥/latest地址、Homebrew及本机升级。当前正式App为2.2.6/20206，原有权限、设置和词库保留，历史符合既有保留策略；完整升级前备份仅保存在本机私有目录，个人内容与具体备份路径不提交Git。

用户要求的“常规Release后本机先试用”已经交付。独立完成边界复核仍保留F04/F05/F34的设备条件，F06/F07/F23/F36的真实应用、键盘与VoiceOver，F03/F09/F11/F24/F25的真实服务、长语音和多设备，F26的个人留出集效果，以及实际App端到端性能、生产父App故障流程和F43的Sparkle回退链。它们没有被发布成功或合成语音替代。

发布后另补F29真实卷验收：复用与已发布源码逐项匹配的69文件模块，在自有64MiB HFS+卷上调用默认生产容量查询和安装入口，仅隔离网络。真实ImportantUsage返回0，fallback正确取得65,495,040字节，低于Turbo的3,340,000,000字节要求；明确空间不足、零请求、无模型产物，卷和镜像已清理。root独立复核代码连接、全部源码摘要与实际结果。未改生产代码或阈值，也未操作正在试用的App；详见[交付验收的F29补充](../testing/2026-12-04-release-and-install.md)。

F31随后补齐原定四项组件契约，详见同一交付验收的生命周期补充。root独立复核真实健康响应转发、未取消外层Task的stopAll路径、实际回调计数，以及进程身份反例/同进程阳性对照；累计3次Tiny加载、1次合成识别，未改生产源码或正在使用的App。首轮外层探测错误与证据不足保留，专门补验后才形成最终结论。
