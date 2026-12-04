# Mouthpiece 全项目优化审计

> 2026-12-04 范围更正：用户已取消全面扩展目标，后续仅保留性能/资源优化和原有功能的体验、正确性修复。2.2.6 已撤回为草稿；失败录音恢复、词库效果观测/逐词核对、额外数据管理界面及连续焦点阻断不再属于实施范围。以下为历史记录，不是继续开发授权。精简后的发行版本为 2.2.3，最终状态以 CHANGELOG 和正式 Release 为准。

初审日期：2026-10-05；续审日期：2026-12-01、2026-12-03、2026-12-04（Asia/Shanghai）。原始审计基线：`317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4`，版本 `2.2.2 / 20202`。F01–F44 的问题描述和行号保留基线现场，当前实施状态见执行台账；前一轮交叉复核基于候选 `fcd039f0`，新增 F45，并重新打开 F07/F08 的残余边界。

结论：现有 SwiftUI、URLSession、SQLite、Keychain 和 Sparkle 足以支撑下一阶段，主要收益来自补齐会话生命周期、结果完整性、个人纠错学习和发布验证。优先处理可能漏字、误写或让已配置功能失效的问题，再优化界面和性能。

本报告列出 45 项问题与优化机会，以及 6 项可精简内容。每项说明证据强度、推荐方案和验收条件。“推荐方案”是在当前个人使用、macOS 原生、按批学习的约束下的选择；外部模型与系统行为仍须按相应验收验证，不承诺未知环境中没有其他缺陷。

2026-12-03 实施更新：F04 已接限时内存恢复，F26 已接请求归因、词条事件和人工范围核对；设计与反例见[本轮验收](../testing/2026-12-03-recovery-and-learning-metrics.md)，最新逐项状态见[执行台账](../plans/2026-12-01-comprehensive-repair.md)。下列初审描述保留历史现场，不表示这些问题在最新候选中仍全部存在。

2026-12-04 续审起点：`82627ee3122c0aa60dc15979d7c2e4505fbcb0e2` 修正了打包解释器来源；随后交叉复核确认词库操作、批量批准、学习撤权和远端待删账本等六项残余。下方保留发现时的规格，不能把这一历史基线视作当前检出状态。

当前源码验收：`bdb44b04c46f4e31b1579c017f20f425c5651786` 的 [CI 47218441196](https://github.com/NotWizard/Mouthpiece/actions/runs/47218441196) 已完成，三个平台各423/423、无失败或跳过，Intel Release编译、静态检查及Qwen冻结/依赖验证通过。六项残余已修复；正式验证另暴露的停止超时测试前提也已用实际HTTP屏障和DEBUG时钟修正，保留生产120秒预算。详见[追补证据](../testing/2026-12-04-learning-residuals.md)。v2.2.6标签的源码与该已验提交一致，仅整理了发布记录；签名包、公开产物、本机安装及实机条件继续以[执行台账](../plans/2026-12-01-comprehensive-repair.md)和[正式流水线](https://github.com/NotWizard/Mouthpiece/actions/runs/47220512917)逐项取证，标签本身不证明交付完成。

## 当前方案总览

交付更新：v2.2.6已正式发布并安装到本机，双架构签名、最低系统和公开资产回读通过；详见[正式交付证据](../testing/2026-12-04-release-and-install.md)。后文的真实输入、设备与效果条件仍保留，不能把交付完成理解为所有环境都已验收。

保留原生 SwiftUI / AppKit、actor、URLSession、SQLite 与 Keychain。自动捕获只提供有出处的样本，LLM 负责批量归纳，用户确认决定词库，实际请求快照与后续新样本负责检验效果。现有技术栈能够完成这条链路，无需新增智能体框架或向量库。

| 范围 | 推荐设计 | 验收核心 |
| --- | --- | --- |
| F01–F09 录音到输入 | 会话独占资源；完整 PCM 与发送解耦；部分结果显式标记；短期恢复；不确定写入不盲重试 | 慢网、取消、设备中断、迟到 AX 均不串会话、不漏掉已保留录音、不重复写入 |
| F10–F15 模型处理 | 完成原因、预算、目的地和权限作为请求契约；替换只扫描原文一次；默认模型集中维护 | 截断/过滤不冒充成功；非法地址零请求；切换配置不把数据送往旧目的地 |
| F16–F23 纠错积累 | 真实用户修改证据；默认 50 条或按日；预算压缩后才分多记录子批；事务批准；自动捕获失败有人工入口 | 普通 50 条一次调用；无修改只作背景；队列能排空；词库编辑与批准不丢更新 |
| F24–F26 词库生效与效果 | 路由能力适配；远端词表按安装实例持有；记录最终发送词表；批准后的独立样本观察 | “已收录、已携带、模型采纳、效果改善”分别判断；不把未知算正确；误用词可停用 |
| F27–F34 本地模型与资源 | 固定权重/依赖/解释器；验证后原子安装；私有 IPC 或 loopback 认证；有界进程生命周期 | 正式签名包在声明系统/架构上实际识别；测量 App 全链路和进程树资源，保留慢样本 |
| F35 隐私与持久化 | 分别说明云 ASR、整理、学习、远端删除；清理有代次；坏数据保留恢复入口 | 关闭后不再提交；本地删除不等于云端删除；损坏账本不能被空队列覆盖 |
| F36–F40 界面 | 操作草稿与实际提交一致；成功后才关闭编辑；三语、键盘、VoiceOver、持久错误反馈 | 完整走通纠正、批准、编辑、失败重试和恢复；不能只凭截图或离屏控件断言 |
| F41–F45 发布 | 共同 CI、固定来源、稳定签名、公钥验包、draft 回读、不可变资产；回退用更高 patch/build | 同一提交的双架构包、最低系统、公开资产、升级备份与实际运行版本分别留证 |

每个编号的具体问题、源码证据、方案与验收继续保留在后文，不将“源码已验”合并成“整体完成”。本轮新增的是既有编号的残余边界，仍按 45 项跟踪。

### 竞品可以借鉴什么，以及不能据此推断什么

查询日期：2026-12-04。以下仅引用产品官方说明，未将其营销声明当作独立准确率实验。

| 来源 | 可确认的设计 | Mouthpiece 的取舍 |
| --- | --- | --- |
| [Typeless 词典与历史指南](https://www.typeless.com/help/quickstart/history-and-dictionary) | 用户纠正后的词可进入 Auto-added；自动和手动词可分别查看、编辑和删除 | 采用真实纠错证据、来源可追溯和可撤销；依照本项目要求先批量归纳、人工批准 |
| [Wispr Flow 功能页](https://try.wisprflow.ai/)与[词典指南](https://docs.wisprflow.ai/articles/4052411709-teach-flow-your-words-with-the-dictionary) | 官方称会从拼写纠正积累个人词典；词典区分识别提示和成文后的纠正规则，并定义整词及长词优先匹配 | 保留词库与确定性替换的不同语义，不把模型建议自动升级为全局强制替换 |
| [Superwhisper 词库指南](https://superwhisper.com/docs/get-started/interface-vocabulary) | 区分随音频的识别提示和转写后程序化替换；明确过多词库可能降低效果 | 以真实纠错筛选词，遵守路由预算，记录裁剪；词库规模不是效果指标 |
| [Superwhisper 上下文说明](https://superwhisper.com/docs/common-issues/context) | 选中文本、应用与剪贴板上下文采集时机不同；切换窗口可能取错上下文 | 只观察本次目标和插入片段，目标变化即保守停止；不默认扫描全屏或通用剪贴板 |

这些页面未公开 Typeless/Wispr 的具体 AX 实现、观察窗口、LLM 提词频率或训练算法，不能声称它们采用“每条”或“每 50 条”方案。50 条/按日来自用户明确需求。Typeless 的[数据控制说明](https://www.typeless.com/data-controls)明确转写及有限上下文可在云端处理，历史同步另为可选；不能将“零保留”误写为“完全离线”。

[Google 的模型偏置说明](https://docs.cloud.google.com/speech-to-text/docs/adaptation-model)指出增强偏置可能同时减少漏认并增加误认。因此本项目同时观察复错和疑似误用，不承诺收录越多就越准。识别原文、LLM 清理稿和用户纠正稿是三种不同证据；只有最后一种支持本项目的个人纠错提词。

### 82627ee3 的残余问题与最小解决方案

以下为 `82627ee3` 的源码和独立交叉复核结论，保留发现时的证据与最小规格，不写成已发生的用户数据丢失。随后实施及真实失败反例见[残余修复验收](../testing/2026-12-04-learning-residuals.md)：六项修复已纳入上述三平台423项完整CI；正式产物与实机条件仍单独验收，不再以此基线文字推断新版本仍有相同问题。

1. **F19：手动词库修改仍可能丢更新。** `VocabularyRulesView.swift:47/54/59` 从尚未刷新缓存的词库构造整表；`AppEnvironment.swift:328–351` 虽串行等待保存，但排队前已经冻结列表。连续增加 A/B 可先写 `[原词,A]` 再写 `[原词,B]`；期间批准 C 也可能被旧快照删除，并在 `HistoryRepository.swift:294–305` 变为 disabled。推荐将添加、重命名、删除作为具体意图交给 History actor，基于事务内最新词库执行并验证重名/过期目标；整表替换只用于显式整体操作。UI 等实际成功才清空或退出编辑，失败保留草稿。验收：阻塞首写后连续加 A/B、同时批准 C、重名与磁盘失败，结果保留全部成功操作，事件与缓存/远端同步一致。无需通用命令框架或乐观回滚系统。
2. **F36/F19：候选拼写草稿与“全部收录”不一致。** `CorrectionLearningView.swift:144/152/185–187` 只把草稿传给单条收录；`:107–109` 调用 `acceptPending()`，后者从数据库读取原词。最小方案把“存在未确认草稿”上报到父视图，在此状态禁用全部收录并说明先逐条确认；保留原有全部收录范围，避免暗改成“仅当前页”。如果以后需要真正批量修改，应另设计可审阅的一次事务，而非此处顺带加入。验收：改字后批量按钮不能偷偷接受原拼写；单条批准使用所见拼写，失败草稿仍在；未编辑时原有分页/批量行为不变。
3. **F07/F13/F39：关闭智能处理不撤销在途学习提取。** 当前 UI 与 `analyze()` 入口要求 `useReasoningModel`，但 controller 的 settings didSet 未处理它从 true→false；已经等待凭据的提取仍使用旧设置，提取入口又沿用默认允许请求。按当前产品语义，关闭时应只撤销本次分析许可并取消分析，继续允许已开启的本地纠错观察；独立分析 revision 阻止旧结果提交，同一许可传到实际 HTTP 发送边界。验收：凭据/请求分别阻塞时关闭，未发送请求为零、迟到响应不提交、批次仍待处理；再次开启后同批次最多提交一次。以后是否让学习与日常润色使用独立开关，是单独产品选择，不扩大本次范围。
4. **F35：损坏的远端待删账本不能当作空队列。** `RemoteResourceCleanup.swift:29–31` 把读取/解码失败一律转为空数组，下一次 reserve 的 persist 可覆盖原文件。推荐仅“文件不存在”初始化为空；读取/解码失败保留原文件，给出可行动错误并阻止会创建新远端资源的请求。已识别资源的删除与修复后重新加载应有明确路径，不把丢失 ID 宣称已删除。验收：缺失、合法、截断 JSON、不可读四种文件；异常文件内容逐字节不变、没有新上传，恢复可读有效文件后队列正常重试。
5. **F32：打包隔离应覆盖每次 Python 调用。** `build-qwen-runtime.sh:12/17` 的 PyInstaller 与许可证脚本尚未使用 `-I`，与同脚本前面的解释器/venv/pip 检查不一致。[Python 对隔离模式的定义](https://docs.python.org/3.12/using/cmdline.html#cmdoption-I)明确忽略 `PYTHON*` 环境和用户 site。推荐所有构建 Python 入口使用隔离模式，并核对派生子进程的环境；不改变已固定版本、锁文件或签名身份。验收：用临时可辨识模块与 `PYTHONPATH`/`PYTHONHOME` 故障环境验证构建拒绝/忽略污染，实际冻结及签后 smoke 仍通过。不能据此宣称现有 CI 产物已经被污染。
6. **F17/F39：失败批次重试需要错误分类和预算。** 当前失败统一通过 300 秒间隔重试，等待期间即使错误不会自行恢复，也可能反复调用同批次；冷却仅在内存，重启会丢失。推荐保留批次，认证/配置错误暂停自动分析并提示修正；超时、网络和明确暂态错误采用有限重试，达到预算等待人工重试；无法验证的模型输出不自动无限重发。按批次身份与相关配置保存失败类别、尝试次数、下次资格时间，配置修正或人工重试可恢复。优先复用现有错误类型与持久化，不新增调度框架。验收使用可注入时钟，检查调用次数有界、重启不会绕过预算，取消不当作一次失败，也不能退化成单条提取。

另外两项是对现有数据的展示改进，优先级低于上述确定性边界：F23 在历史详情复用已存捕获结果，解释“未确认／人工补充”，连接现有补充入口；F26 在同一详情展开请求说明，复用已存的 `mechanism / omittedCount / notCarriedReason`，显示客户端实际携带、裁剪或未携带。无需重存全文或新增遥测。验收分别覆盖捕获拒绝、人工稿、词表超预算、不支持热词、远端同步未就绪；文案不把“携带”说成“模型采纳”。当前汇总页已有指标计算，保持现有分母与未知状态。

F41 将冻结验收前移到打标签之前：每个非tag的macOS26源码候选复用现有脚本验证冻结导入、许可证、依赖及 HTTP 边界，不下载模型权重。曾按本次push路径判断，但真实CI失败后发现，下一次仅改测试可能跳过前一轮尚未执行的运行时改动，因此已移除该判断。无模型检查只证明请求边界，正式签名包推理仍由 Release 验收，不能互相替代；解释器首装也不能替代实际冻结。

交叉责任：前端 Agent 提出词库交互问题，由后端 Agent 与 root 独立核对；后端 Agent 提出分析许可与重试问题，由前端 Agent 与 root 核对；运行时验收 Agent 独立检查上一轮打包作者的隔离方案及远端清理，root 对照当前源码。源代码分析与运行反例、协议 fixture、真机验收分别记录。

### 外部兼容性与实际效果的剩余验收

- **真实输入框：** 原生、浏览器 textarea/contenteditable、真实 Electron/编辑器、终端分别验证插入→修改→正确历史关联→批次可用；另外覆盖 IME、快速发送、焦点切换、重复锚点和安全输入。支持与拒绝都要可解释；读取探针不能代替闭环。
- **系统授权：** Apple [macOS 27.3 权限说明](https://support.apple.com/en-us/149699)新增部分应用按目标 App 授权及每次询问的情形。把逐目标拒绝/撤权加入 F23/F36 兼容矩阵；`AXIsProcessTrusted()` 不应被产品文案解释成任意目标都能读取。当前未在 27.3 实测，不能直接判定现有实现失效，也不要求用户扩大权限。
- **准确率：** 先完成真实的约 50 条归纳和人工批准，再使用批准之后的独立新会话观察 n/N、未知和疑似误用。需要 WER/CER 时另外建立用户同意的参考转写与同录音开关词库对照；合成音频成功、无修改及词库条数均不构成准确率提升。
- **发布与安装：** 残余源码问题先修复并取得当前提交完整 CI，再做正式签名、最低系统、公开资产回读和升级前一致性备份。已获用户授权的正常 Release→本机试用仍保持；试用承担真实反馈，不替代已知确定性问题的修复。

## 方案的完成边界

每个 F 编号下保留问题、推荐设计和验收条件；执行台账记录实际进度。这里的目标是完整、可验证且能回退的方案。第三方应用的 AX 实现、云模型和麦克风驱动无法由本项目控制，因此不存在对所有环境都有效的“完美”保证。

| 验收层次 | 本轮必须解决什么 | 什么证据才能关闭 |
| --- | --- | --- |
| 确定性正确性 | 会话归属、录音完整性、重复写入、批次/事务、供应商字段、词库同步与隐私撤权 | 生产路径的失败反例变为正确行为，交叉复核和当前提交完整 CI 通过；旧提交测试不替代新修改 |
| 可安装的发布包 | 运行时装包、签名、公钥验包、最低系统、迁移与升级、下载资产一致性 | 同一候选的 ARM/Intel 产物验证及发布后回读；CI 编译成功不等于已发布或已安装 |
| 输入兼容性 | F06/F07/F23/F36 的真实输入框、敏感框、键盘及无障碍流程 | 分应用/控件记录成功与保守拒绝；有误捕获、误写或越权必须修复，无法读取必须可见地回到人工补充 |
| 识别与资源效果 | F09/F24/F26/F33/F34 的长音频、词库收益、弱音、冷启动与内存 | 同条件的独立样本或设备测量；结果不足时标未知，不以词库数量、无修改或合成音频宣称准确率改善 |

长期效果不是无限加功能的理由，也不能预先标为已通过。先交付安全、可解释的采集与回退能力，再按用户已提出的本地试用收集反馈；完整项目目标仍保留未完成的实机和发布条件。

### 2026-12-04 查询对方案的约束

- Apple 的 [Accessibility 模型](https://developer.apple.com/library/archive/documentation/Accessibility/Conceptual/AccessibilityMacOSX/OSXAXmodel.html)说明属性、动作和通知由目标应用提供；标准控件与自定义控件可能不同。据此，本项目应按控件验证，不能宣称一个 AX 权限就覆盖所有浏览器、终端和编辑器。该文档是架构依据，不能替代当前版本实测。
- Apple 的 [默认按钮约定](https://developer.apple.com/documentation/appkit/nswindow/defaultbuttoncell)区分响应链消费回车与窗口默认动作。F36 的最小修复让只读文本区的无修饰回车进入现有默认动作，同时保留 AppKit 修饰键语义、禁用状态和忙碌保护，避免再造一套提交快捷键。
- Google 的 [模型偏置说明](https://docs.cloud.google.com/speech-to-text/docs/adaptation-model)明确存在漏认与误报的权衡。F26 同时保留复错和疑似误用的 n/N；只有之后的独立样本能用于评估，提取词条的原批次不能证明收益。
- Sparkle 的 [安全与可靠性记录](https://sparkle-project.org/documentation/security-and-reliability/)支持保持 2.9.6 的安装器修复，并单独验证更新链；其中 root 进程条件不能套用于普通 Mouthpiece GUI 进程，稳定自签名也不等于 Apple 公证。

### F23 / F26 的后续验证方法

跨应用使用带唯一标记的临时文本，逐项验证插入→用户修改→稳定读取→正确历史关联→批次就绪，分别记录原生文本框、Chrome textarea/contenteditable、真实 Electron 编辑器和终端；读取探针或自制 Electron 页面不能替代完整真实应用流程。输入法组词、发送后控件消失、焦点切换、重复锚点和安全输入单独验证，不能把拒绝观察算成“没有错字”。当前 Chrome 探针因实际前台目标不匹配而停止，仅证明本次测试条件未满足，不代表 Chrome 不兼容。

个人词库先完成一次正常的约 50 条归纳，再观察批准之后的新会话，并按供应商、模型、语言和处理配置分组。报告观察覆盖、明确核对的复错与疑似误用，各自展示 n/N 和未知数。要进一步比较 WER/CER，另用用户同意的参考稿和同录音开关词库对照；不为取得指标而默认长期录音或上传历史。没有足够分母时继续观察，而不是预设几天后一定有效。

### F19 / F25 / F35 的再次交叉复核

F19 的首次迁移继续以设置词库为输入。检查真实旧正式提交 `317fcae3` 的启动代码后确认，旧版每次启动本就用设置覆盖 SQLite 字典；把旧库独有词自动合并会复活用户可能已经删除的词。本次采用升级前一致性备份保留恢复入口，不新增一份长期隐藏词库副本。现有 SQLite backup 导出可处理 WAL；实际安装前仍须退出 App 并备份相应设置和数据库，不宣称已有备份而未执行。

F25 真实服务类加阻塞 HTTP fixture 已证实，A 同步中批准 B/C 后只提交 A。最小修复分离“最新设置发起同步”和“听写按自己的配置查询”，一个 worker 只继续最新目标；旧录音不能把远端词表改回去。同步更新可变远端 ID 前使旧 digest 失效，未知结果不能宣称旧词仍已就绪。状态带单调事件序号，界面只显示配置状态；不记录密钥或词表正文到日志，不把 ready 解释成识别收益。

F35 旧删除队列允许累计超过 256 项，同 ID 在重启后的 ready 状态改变后还能重复入队。方案是在新建资源前预留容量，每轮只处理有限条目，失败记录轮转而不永久挡住其他 ID；只有确认成功或不存在才移除。满额时暂停会新建远端资源的请求，并提供可理解的错误；旧超量队列保留，不用到期删除记录冒充远端已删除。[Soniox 删除协议](https://docs.soniox.com/api-reference/stt/transcriptions/delete_transcription)要求分别删除转写和文件，并可能拒绝处理中的转写；[AssemblyAI 删除协议](https://www.assemblyai.com/docs/pre-recorded-audio/delete-transcripts)针对转写 ID 操作。因此本地清空、发出 DELETE 与远端完成删除仍是不同状态。

## 审计依据与边界

- 初审检查了 55 个生产源码文件所在的全部功能模块，当时生产源码共 17,472 行；11 个测试文件共 6,430 行。关键运行链路逐段审阅，界面与测试按行为、调用点和断言抽查。续审读取了初审以来全部生产代码差异。覆盖记录见文末，不将文件计数当作测试覆盖率。
- 初审执行了远端 fetch；续审以当前工作区为准。已有 README.md、README.en.md、麦克风恢复验收文档的未提交修改及未跟踪目录均保留。
- 隔离脚本直接编译当前生产方法，复现了 10 个确定性场景；另验证了子进程正常超时与预先取消两个正向场景。脚本不会调用模型、读取真实历史或更改剪贴板。
- 查询了 Apple、OpenAI、Anthropic、Google、Deepgram、Soniox 的官方资料，并核对实际打包版本的 sherpa-onnx 和 Sparkle 源码。供应商文档均以本次查询为准。
- 历史基线 fe4a781d 的 [CI](https://github.com/NotWizard/Mouthpiece/actions/runs/36663944825) 失败，而同一提交的 [Release](https://github.com/NotWizard/Mouthpiece/actions/runs/36663945385) 成功。其硬件用例跳过、格式错误和桌面状态耦合已有后续修复，不能据此断言当前 CI 仍失败；当前复核见 F41。
- 初审阶段没有安装新 App，没有运行真实云模型、录音或跨应用写入，也没有重跑完整 XCTest；后续实施的测试与真实窗口证据另见执行台账。真实识别准确率、目标输入框兼容性和硬件故障复现仍是明确的验证缺口。
- 2026-08-21、2026-09-05 旧审计仅用来排除已解决的问题。诸如无自动粘贴时卡在 processing、错误处理自等待、OpenAI SSE 中途错误被接受、整理超时无法返回等既有修复，不重复计为本轮新缺陷。

证据标签：**复现**＝当前生产方法的隔离调用已证实；**源码**＝代码路径明确，尚未做对应真机复现；**官方**＝外部契约有一手资料；**建议**＝有依据的设计取舍或待测优化。P1 优先于下一轮长期试用，P2 在可靠性修复后处理，P3 以维护成本或实测收益决定。

## 运行、输入和模型结果

### F01 · P1 · 会话取消后，旧任务仍可能影响新会话〔源码〕

`start()` 在捕获目标应用等多次 await 之后才检查 session；失败状态允许新会话开始，而旧失败任务仍在清理共享音频、媒体和 provider。2.2.2 已增加音频 captureID、启动取消处理，以及 Onboarding 的 captureTask/stopTask，这部分应保留；协调器中跨 await 后修改目标或清理新会话资源的风险仍需专门验证。[启动代码](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L186)、[失败清理](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L919)。

推荐让会话持有自己的音频启动句柄、provider、目标和取消任务；`stop(sessionID:)` 只关闭该会话拥有的资源。所有可能更改共享状态的 await 返回点检查所属会话；准备、运行、清理各阶段都采用同一约束。保留现有 actor 与状态机即可，不需重写调度框架。验收：在每个启动 await 注入延迟，执行“开始→取消→再开始”，旧任务不能停掉新麦克风、覆盖目标、隐藏胶囊或粘贴旧结果；引导退出后麦克风最终关闭。

### F02 · P1 · 网络发送速度会影响本地音频完整性〔源码〕

同一个串行消费者先追加 PCM，再 await provider.send；上游 AsyncStream 不限长度。网络慢时，后续帧滞留在队列，停止时的 3 秒 drain 到期会取消消费者，兜底只拿到已经消费的 PCM。[队列](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L212)、[消费](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L607)。

推荐把完整音频的保存与网络发送分开：采集一侧先保留有序帧，网络侧使用有字节上限的发送队列；超限立即标记实时结果不完整并停止这条连接，停止录音后用完整音频走已获用户允许的兜底。不能简单把现有队列换成丢弃旧帧的 bufferingNewest。验收：发送停顿 10 秒、半途断网、停止时超时，保留 PCM 的帧数和哈希始终与采集输入一致；队列内存有上限。

### F03 · P1 · 实时识别的部分结果可能被标为完整完成〔源码〕

Deepgram、AssemblyAI、Volcengine 收尾超时后返回已有文字；Soniox 收尾等待还未读取 `connectionError`。协调器即使捕获 finalize 错误，只要已有 partial 就不会进入整段音频恢复。这会把缺少尾句的文字正常插入。[收尾接受路径](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L375)、[Soniox](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/SonioxRealtimeProvider.swift#L136)。

推荐把 finish 返回值改成最小的结果结构，包含文字、是否完成、未完成原因。只有终止确认且没有掉帧才是完整结果；不完整时优先用完整录音按既有许可兜底。无可用兜底则保存并明确标注部分结果，由用户决定插入。验收：断开在最后一句、缺终止帧、终止帧前收到错误，均不能静默显示完整成功；正常完成不增加额外模型调用。

### F04 · P2 · 麦克风断开及过早实时错误缺少录音恢复入口〔源码〕

输入设备中断会直接 fail，随后 reset 清空 PCM；实时专用路由在尚无 partial 时也可能直接失败。已有“finalize 失败后兜底”不能覆盖这些更早阶段。[中断与降级](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L639)。

推荐将设备错误、网络错误、用户取消分开处理。前两者保留本次已录部分并提供重试/恢复；用户取消则按取消约定丢弃。默认先用内存中的短期恢复句柄，只有用户开启崩溃恢复才将音频写入受限的临时文件并设置过期清理。验收：蓝牙掉线或拔麦后，已说内容可恢复；用户按 Escape 后不会被重新上传或保存为待恢复录音。

### F05 · P1 · 各阶段有超时，但停止和退出没有完整上界〔源码〕

部分音频启动是不可取消的 continuation；batch/local 请求、媒体恢复及 provider.cancel 没有统一总预算。AppEnvironment 虽给 stop 3 秒，之后仍 await 初始化、安装和其他清理；AppDelegate 等待其完成才退出。[退出](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/AppEnvironment.swift#L317)、[音频启动](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Audio/AudioCaptureService.swift#L229)。

推荐先取消会话所有权并禁止迟到副作用，再按剩余总预算清理网络和进程。复用已有可取消请求与 SupervisedProcess；阻塞的系统调用只能作废其结果，不能把 Swift Task.cancel 当作底层取消。若真机证实 HAL 长期阻塞，再考虑进程隔离。验收：模拟请求不返回、HAL 启动迟到和忽略 SIGTERM；界面可取消，退出在规定预算内结束，恢复后无录音或模型孤儿进程。

### F06 · P1 · AX 写入超时后重试可能重复插入〔源码、官方〕

AX 写入在不可取消的后台调用中执行，3 秒超时被返回为 `notInserted`，随后可能再次 AX 写入或模拟粘贴。原调用迟到完成时会产生重复或覆盖。写入后只检查“文本是否变化”也不能证明变化正是本次插入。[代码](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/TextInsertion/TextInsertionService.swift#L389)。Apple 提供了底层 [AX 消息超时设置](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout)，其超时同样不能视作撤销已发出的写入。

推荐区分成功、确定未写入、结果不确定、权限拒绝。仅“确定未写入”可以自动换通道；不确定结果应校验期望的文本增量，不能确认则提示用户核对或手动复制。为读取和写入设置底层 AX 超时，并限制实际在途请求。验收：让 AX 写入在超时后才完成，最终文字最多插入一次；验证失败不会再次覆盖正在编辑的输入框。

### F07 · P1 · 敏感保护尚未覆盖音频上传和所有输入目标〔源码〕

SensitivityGate 依据开始时的应用名和 bundle 关键词识别敏感应用；它控制整理、历史和插入，没有控制云端 ASR 上传。浏览器中的密码框不会因浏览器名称被识别，Secure Input 检查又发生在较晚的粘贴阶段。[策略](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/TextInsertion/TextInsertionService.swift#L86)、[云 ASR 启动](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L247)。

推荐在录音前检查可识别的安全输入状态、控件类型和用户排除应用，明确生成本次允许的音频上传、LLM、历史、学习、剪贴板、插入策略。插入前重新核对实际目的地；目的地变化后采取更严格的策略，不能沿用旧的许可。未知控件显示无法确认，提供用户主动停用学习的入口。验收：密码管理器、浏览器密码框、普通网页、开始后切换到敏感窗口分别测试，各数据出口均受同一策略约束；说明清楚第三方 ASR 仍需上传音频的配置。

### F08 · P2 · 剪贴板兜底的耗时与“成功”含义需要收紧〔源码〕

剪贴板快照在主线程读取全部类型，可能涉及大图片或延迟供数；CGEvent 已发送并不表示目标应用已经粘贴。目前还可能主动把用户切走的原应用重新激活。[快照和粘贴](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/TextInsertion/TextInsertionService.swift#L530)、[目标激活](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/TextInsertion/TextInsertionService.swift#L265)。

推荐优先使用已验证 AX 通道；对无法安全快照的大型/延迟剪贴板内容停止自动覆盖，保留文字供手动复制。区分“已发送粘贴”和“已确认写入”，发送前再次检查会话、前台应用和安全状态。保留现有 changeCount 校验及 concealed/transient 标记。验收：大图片、文件列表、用户途中复制其他内容、目标窗口关闭时不破坏原剪贴板、不误报已写入、不强制抢回焦点。

### F09 · P2 · 30 分钟统一录音上限与供应商限制不一致〔源码、官方〕

16 kHz 单声道 PCM 每分钟约 1.92 MB，30 分钟约 57.6 MB，尚未计入 WAV 和表单复制。OpenAI 文件接口上限是 25 MB；百炼兜底代码限制 WAV 为 7.4 MB，约四分钟。[最大时长](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L981)、[百炼限制](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/BatchTranscriptionClient.swift#L222)、[OpenAI 文档](https://developers.openai.com/api/docs/guides/speech-to-text)。

推荐按实际路由维护输入字节、时长与模型能力，在接近限制时提示。超长场景使用语音边界分段，顺序合并并处理边界重叠；大文件通过文件上传降低复制峰值。Parakeet 现有固定 15 秒切分也应评估断词。验收：4、10、30 分钟录音的每段请求都满足限制，边界词不丢不重，取消会清理临时音频；普通短听写仍保持单次请求。

### F10 · P1 · Anthropic、Gemini 的截断结果被接受〔复现、官方〕

两个响应解析器只提取文字，没有检查完成原因。隔离输入 `stop_reason=max_tokens` 和 `finishReason=MAX_TOKENS` 都返回 `partial output`。[解析器](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Reasoning/ReasoningService.swift#L421)。这两个字段分别表示输出达到上限，见 [Anthropic](https://platform.claude.com/docs/en/build-with-claude/handling-stop-reasons)、[Gemini](https://ai.google.dev/api/generate-content#FinishReason)。

推荐为各 API 定义正常结束条件，拒绝长度截断、过滤中断和错误响应中的残留文字。普通整理回退到原 ASR，学习批次保持未处理供重试。验收：正常、截断、过滤、空响应的 fixture 均覆盖；只有完整输出能替换原文。

### F11 · P1 · 两个默认模型已停用〔源码、官方〕

界面与请求仍默认使用 `claude-3-5-haiku-latest`、`gemini-2.0-flash`。[默认值](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/ProcessingSettingsView.swift#L256)。官方记录显示 Haiku 3.5 于 2026-02-19 退役，Gemini 2.0 Flash 于 2026-06-01 关闭。[Claude 退役记录](https://platform.claude.com/docs/en/about-claude/model-deprecations)、[Gemini 退役记录](https://ai.google.dev/gemini-api/docs/deprecations)。本轮没有使用真实密钥验证用户账户上的请求。

推荐先用官方仍支持的兼容模型替换空配置的默认值，并使 UI 与请求读取同一处定义。本次官方推荐替代分别为 Haiku 4.5 与 Gemini 3.6 Flash，实施时再验证账户可用性与文本整理质量；用户手动填写的模型只提示迁移，不静默改写。验收：每个可选提供商有一个实际可用的默认配置；定期契约检查覆盖默认模型退役，不只检查二进制下载。

### F12 · P2 · 替换规则会改词内部并产生连锁替换〔复现〕

当前逐条对已经修改的结果继续替换：`AI→人工智能` 会把 OpenAI 改成 Open人工智能；`A→B、B→C` 会把 A 改成 C。“长词优先”也不能阻止后续短词修改长词的替换结果。[代码](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Reasoning/ReasoningService.swift#L68)。

推荐一次扫描原文、最长匹配优先，替换结果不再参与本轮匹配。整词与任意子串是不同产品语义：给现有规则保留明确语义，在预览中展示影响，新增词条默认采用适合该语言的边界策略。验收：重叠词、连锁规则、英文大小写、CJK、emoji 都有真实输入输出断言；历史规则迁移不会静默扩大范围。

### F13 · P2 · 整理指令、转录数据和预算应成为明确契约〔源码〕

整理指令和转录文本合成一个 user 消息；所有偏好词和自定义提示词直接拼入请求。批量学习虽声明输入不可信并校验证据，仍缺少提供商级 token 预算和响应读取上限。[请求](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Reasoning/ReasoningService.swift#L250)、[提示词](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Reasoning/ReasoningService.swift#L91)。

推荐将稳定整理规则放入 API 支持的 system/developer 或 systemInstruction，转录作为明确的数据消息；按输入、术语、输出预留预算。对不支持某字段的自定义兼容服务明确降级，保持无工具调用。模型提示不能替代发送前的隐私控制。验收：转录中出现“忽略规则”、伪造分隔符、长词库、超长输出时，应用不执行其中指令、不无限读取，也不把超限结果当成成功。

### F14 · P2 · 日志和错误正文没有统一执行隐私与大小边界〔源码〕

DebugLogStore 已有开关、脱敏及轮转，但本地模型 stdout/stderr 直接写另一类文件，部分 provider 直接写 OSLog；这些不受同一开关和 debug-* 清理限制。ProviderErrorSanitizer 截短结构化错误消息，但未进行完整的密钥脱敏；部分 HTTP 错误先读取整个正文再截短。[本地日志](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L333)、[错误解析](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/ProviderErrorSanitizer.swift#L1)、[日志清理](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Diagnostics/DebugLogStore.swift#L91)。

推荐所有应用诊断走同一个策略；子进程错误使用有限长度的内存尾部，开启诊断才写盘，并设置轮转。用户界面优先显示状态码、可采取动作与安全的请求标识；供应商原文在读取阶段限长，再脱敏。验收：关闭诊断后无新增应用诊断文件；人工构造含密钥、路径和大正文的错误，UI 与日志均不会暴露完整内容。不能宣称正则能过滤所有个人信息。

### F15 · P1 · 非法自定义地址会静默变成 OpenAI 地址〔复现〕

自定义远程 HTTP 地址经过 normalize 后变成 `https://api.openai.com/v1`，provider 仍为 custom，后续可能携带自定义密钥与文本发往非用户选定的服务。当前校验能阻止远程明文 HTTP，但失败时的改址语义有问题。[规范化](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/AppSettings.swift#L147)。

推荐非法地址保存失败并显示字段错误，保留用户输入供修正；拒绝 URL 用户名/密码，维持 HTTPS 与显式 loopback HTTP 规则。不同主机的重定向应受限制，不自动携带请求体去新目的地。验收：非法、含 userinfo、含 query/fragment 的自定义地址不会产生任何网络请求；纠正后请求才发往展示的最终主机。

## 个人纠错学习与词库效果

### F16 · P1 · 未结束记录能挡住整个学习队列〔复现、源码〕

select 只取从第一条起连续 ready 的前缀；捕获流程异常的 catch 没有确保记录结束。隔离验证中，一条未结束记录后有 50 条 ready 记录，仍选出 0 条。[选择](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/CorrectionLearning.swift#L48)、[捕获](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/CorrectionLearningController.swift#L95)。

推荐给编辑观察记录可恢复的到期状态，所有结束路径都完成或明确放弃观察，失败状态可重试。暂未结束的条目不应永久阻塞后续批次；按稳定次序选取已经完成的记录，迟到人工纠正通过 revision 重新进入批次。验收：磁盘写入异常、观察取消、应用切换和进程重启后，队列能继续前进，且正在编辑的文本不提前发送。

### F17 · P2 · 按天批次超大时会重复失败〔复现〕

按天固定最多取 100 条，不使用数量配置。验证中把数量调到 10，仍取 100 条并超过 300,000 字节上限；当前错误提示却让用户调小次数。[代码](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/CorrectionLearning.swift#L53)、[文案](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Resources/zh-Hans.lproj/Localizable.strings#L324)。

推荐保留你要求的“几十条一起分析”，同时设有效上下文预算：优先保留真实改动及邻近上下文，未改记录作为简短背景；超额拆成稳定的多记录子批次。单条仍超限时明确标记并允许用户缩短，不让它永久占住队首。按天与按数量共用预算函数。验收：50 条普通记录只调用一次；超大日批次可有限次排空；重启、重试不重复确认或丢记录。

### F18 · P2 · 证据校验会拒绝真实的局部纠错〔复现〕

校验要求正确词在整条原文中完全不存在、错误词在整条改后文中完全消失。因此“比较 Mouthpiece 与 Mouth peace”改成“比较 Mouthpiece 与 Mouthpiece”的有效证据被拒绝。[校验](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/CorrectionLearning.swift#L109)。

推荐基于原稿与纠正稿的局部 diff 校验替换区间，再关联模型提出的词条。保留严格来源约束，但允许别处已有正确词或另一处仍有错误词；无法唯一定位就留待人工确认。验收：重复词、只改其中一次、连续多处修改、Unicode 字符边界都能区分；未改内容仍不能成为正确性证据。

### F19 · P2 · 词条批准与实际生效跨两个存储，缺少原子性〔源码〕

批准先更新内存与延迟写入的 UserDefaults，再异步写 SQLite 词库和 accepted 状态；启动时又以 UserDefaults 的 preferredTerms 覆盖数据库词库。异常退出可留下“已收录”与实际词库不同的状态。[批准](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/CorrectionLearningView.swift#L139)、[保存](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/AppEnvironment.swift#L247)。

推荐词库与学习批准状态统一在 SQLite 事务中提交，settings 中只保留供请求读取的派生快照。迁移时以现有用户词库为输入，保留原始备份；提交成功才更新 UI。若暂不迁移，至少先持久化词库、成功后标 accepted，并在启动修复不一致。验收：在每一步模拟退出或写失败，重启后词条状态和请求使用的词库一致。

### F20 · P2 · 单行损坏可使学习整体不可恢复〔源码〕

JSON 行按顺序整体解码，一条损坏即抛错；启动恢复失败会设置 isStopped，而清除后没有重新配置这个状态。[读取](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/HistoryRepository.swift#L505)、[配置](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/CorrectionLearningController.swift#L51)。

推荐逐行识别损坏项并隔离，提示数量而保留正常数据；“重试/清除学习记录”真正重启学习控制器。数据库不可用与单条 payload 损坏应分别处理。验收：插入一条坏 JSON 后其他记录仍可归纳；清除或修复后无需重启 App 即可恢复；坏记录原始字节仅在用户选择保留诊断时保存。

### F21 · P2 · 人工纠正可能显示保存成功，实际上未写入〔源码〕

saveCorrectionSample 使用 `try? record(...)`，历史已删除、原文不匹配和数据库读取异常都会直接 return；上层随后关闭编辑器。人工修正旧记录还会取消当前记录的观察。[保存](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/HistoryRepository.swift#L411)、[手动流程](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/CorrectionLearningController.swift#L149)。

推荐返回明确的保存结果：已保存、历史已变更/删除、运行错误。编辑器只有事务成功才关闭；修正旧记录不取消与之无关的当前观察。选中文字的快捷入口显示对应原稿与应用，由用户确认关联。验收：编辑期间删除历史、写失败、同时在另一输入框听写，均不会假成功或把纠正挂错记录。

### F22 · P2 · 学习状态刷新反复全量解码〔源码〕

每次 refresh 读取全部待处理样本和全部候选；查看单条证据也读取整批数据；完成批次与清理证据存在内存扫描。记录数量受历史保留限制，但单条文本可较长。[刷新](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/CorrectionLearningController.swift#L71)、[事务扫描](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/HistoryRepository.swift#L443)。

推荐把 ready、revision、处理状态和时间等查询字段放入列，使用 COUNT、LIMIT、按 ID 查询及适当索引；候选列表分页，证据正文按需取。嵌套扫描先用 Set/Dictionary 消除。下一次模式变更用 SQLite user_version 和事务化迁移即可，不引入 ORM。验收：接近 2,000 条上限时，打开词库和查看一条证据不解码整个正文集合；迁移失败可恢复旧库。

### F23 · P2 · 自动捕获的兼容范围需要可观察、可补救〔源码、建议〕

当前采用 750 ms 轮询、最长约 90 秒、稳定约 2 秒和严格前后锚点。它在普通文本框中保守有效，但快速发送、输入法组合态、虚拟编辑器、超长文档和终端不具备同样条件。[捕获锚点](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/TextInsertion/CorrectionCapture.swift#L13)、[观察循环](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/CorrectionLearningController.swift#L95)。

推荐建立按应用/控件的兼容矩阵：支持时使用 AXObserver 变化通知并保留有界轮询兜底，只观察这次听写的片段。对输入法组合态、焦点变更和无法确认的文本停止自动学习，显示具体原因，并保持“选中纠正稿”和“历史补充”两个入口。此方案不要求全局键盘记录或扫描任意页面。验收：原生、Safari/Chrome、Electron 编辑器、终端分别报告成功率与拒绝原因；未确认文本绝不作为人工纠正。

### F24 · P2 · ASR 的热词、模型与分段契约不一致〔复现、源码、官方〕

Deepgram 两条路径没有发送 preferredTerms；AssemblyAI batch 未传热词，实时模型又没有直接采用配置的 model；Volcengine 请求未传词库；Soniox 虽传 terms，但没有上下文总量上限。Bailian、Mistral、Whisper 等已有各自入口。OpenAI gpt-transcribe 已支持专门的 keywords 字段，当前仍主要依赖 prompt。[Deepgram](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/DeepgramRealtimeProvider.swift#L40)、[批量请求](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/BatchTranscriptionClient.swift#L25)。[Deepgram 的参数与预算](https://developers.deepgram.com/docs/keyterm)、[Soniox 8,000 token 上限](https://soniox.com/docs/stt/concepts/context)、[OpenAI 上下文参数](https://developers.openai.com/api/docs/guides/speech-to-text)。

另已复现：AssemblyAI 的 mergeTurn 根据文字内容去重，两次真实相同语句只保留一次；应依据服务返回的 turn_order 区分语句及其格式化更新。[分段合并](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/AssemblyAIRealtimeProvider.swift#L196)、[官方 Turn 协议](https://www.assemblyai.com/docs/streaming/api-spec/streaming-websocket)。

推荐用一个小型能力表记录每条路由的热词字段、数量/token 限制、语言映射、模型选择与 fallback 能力；按模型适配，限制无效字符和总长度。没有实现的能力在 UI 明示。先按用户确认、近期纠正、手动置顶选相关词，避免无限扩大词库；Deepgram 接入时同时考虑官方文档中的 redact_usage，避免个人热词进入使用记录。验收：每个请求 fixture 断言实际模型、语言与热词；重复语句不丢失，同一 turn 的格式化更新不重复；收录词条后有可测的识别收益，且无无关词幻觉上升。

### F25 · P2 · 百炼远端词表所有权与同步时机不清晰〔源码〕

FunASR 查找固定 prefix 为 mouthpiece 的第一张远端词表并更新，多设备共用密钥时可能互相覆盖。词表同步还在开始实时连接时执行，单次网络请求超时 10 秒、状态可多次查询。[代码](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/BailianRealtimeProvider.swift#L470)。

推荐保存本安装实例拥有的 vocabulary ID，并校验所属模型；不要更新仅因同名前缀而发现的未知词表。词库批准后合并同步，听写开始优先使用上一份可用词表；新词未同步应明确提示。复用缓存和单个同步任务即可。验收：两台设备共享密钥不会覆盖彼此词表；同步服务失联不拖住录音；再次上线后同步最终确认的词库。

### F26 · P2 · “越用越准”尚无可验证的指标与回退〔建议〕

当前记录的是候选、证据和 accepted/ignored 状态，无法证明收录后关键词错误减少，也难以定位哪个词造成误偏置。完整链路并不等于准确率提升。[学习模型](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/CorrectionLearning.swift#L19)。

推荐先做本地指标：可观察输入占比、真实纠正数、候选接受率、同一词复错率、添加后误替换率，以及 ASR/整理/插入各阶段 p50/p95。评估集按时间分开，避免用刚提取词条的同一记录证明效果；保留词条停用和撤回入口。批准的错误写法可作为 LLM 上下文提示，但不要未经用户选择转为强制替换。验收：每批 50 条仍只做一次提取；既有录音样本与后续留出样本均能比较启用词库前后效果；默认不上传诊断或原始音频。

## 本地模型与音频资源

### F27 · P1 · Whisper Turbo 下载成功却无法被运行层识别〔复现〕

安装器把 turbo 存为 ggml-large-v3-turbo.bin，运行层却查找 ggml-turbo.bin。对同一个稀疏模型 fixture，安装器返回已安装、运行层返回模型不可用。[安装命名](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelInstallationService.swift#L371)、[运行命名](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L467)。

推荐在已有 LocalModelDescriptor 中保存唯一的本地文件名，让下载、检查、删除与启动使用同一字段。兼容历史名字时只读迁移，不重复下载大文件。验收：遍历全部目录项，安装判定和运行判定一致；Turbo 真正加载并识别一段音频。

### F28 · P1 · Qwen 的安装位置与 Release 安全策略互相冲突〔源码〕

安装器在用户缓存中建立 Python venv；Release 只允许启动 App Bundle 内的二进制，而打包脚本没有提供 mlx-qwen3-asr。UI 仍允许安装并选择它，模型文件完整不等于运行时可用。[候选路径](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L519)、[产物声明](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/scripts/verify-native-artifact.sh#L45)。

推荐为正式提供的 Qwen 功能制作固定版本、随 App 签名的运行时，主进程只启动这一份；模型权重仍可下载。上线前以“运行时、模型、平台支持、健康检查”共同判定可用。若暂时无法提供运行时，应禁用安装入口并解释原因，不能通过放开任意用户目录执行绕过问题。验收：全新 Apple Silicon 用户无需开发环境可完成安装与离线识别；Intel 明示不支持；Release 产物门禁包含该运行时。

### F29 · P1 · Parakeet 重装缺少原子替换，模型完整性校验不足〔源码〕

Parakeet 先删除旧目录再 move 新目录，失败会失去已有模型；模型只检查所需文件非空。Whisper 有原子替换辅助函数，但 expectedSHA256 实际传 nil。Qwen 检查 config 和任一权重扩展名，不能证明所有分片齐全。[安装](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelInstallationService.swift#L265)、[校验](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelInstallationService.swift#L83)。

推荐统一“同一文件系统暂存→清单与哈希校验→最小加载检查→原子替换”，旧版本保留到提交成功。下载源固定 revision 和预期 hash；解包时拒绝越界路径和逃逸符号链接，设置解包大小与可用磁盘检查。验收：坏包、断网、磁盘不足、交换失败，旧模型仍能使用；不完整新模型从不显示已安装。

### F30 · P1 · Parakeet 服务的监听范围超出本机〔源码、上游〕

应用只传 --port，没有监听地址。锁定的 sherpa-onnx 1.12.23 实现使用 `listen(asio::ip::tcp::v4(), port)`，即 IPv4 通配监听，而客户端连 127.0.0.1 并不能限制服务端。是否能从局域网访问还取决于主机防火墙，本轮未运行该服务验证。[启动参数](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L228)、[锁定上游实现](https://github.com/k2-fsa/sherpa-onnx/blob/v1.12.23/sherpa-onnx/csrc/offline-websocket-server-impl.cc#L285)。

推荐在打包的服务端显式绑定 loopback；若该版本没有 host 参数，做最小上游补丁构建。另为本地服务加入随机会话凭证和 Origin 校验，或在支持时采用私有 IPC；loopback 本身不能阻止本机其他进程或某些网页访问。验收：lsof 只出现 loopback，局域网无法连接，未认证请求被拒绝；正常识别不受影响。

### F31 · P2 · 本地服务的启动、健康与进程身份应进一步收紧〔源码〕

ensure 在 await 健康检查期间可重入，尚未登记的启动可重复发生；HTTP 200～499 都被当作 ready，端口占用也被当成服务已启动。路径 containment 只做字符串规范化，未解析 symlink；孤儿清理校验路径但未比对进程启动时间。[启动和健康](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L182)、[身份检查](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L579)。

推荐每个引擎保存一个共享启动 Task，切换模型或停止使其 generation 失效；健康检查验证成功状态、模型及会话凭证。执行路径解析真实路径并校验预期签名；回收进程验证 PID、可执行文件及启动时间。复用已有进程监督停止机制，去掉 actor 内的 Thread.sleep/waitUntilExit。验收：并发两次启动只生成一个服务；端口被别的服务占用不误判 ready；取消期间启动成功也被清理；不会误杀 PID 复用后的进程。

### F32 · P2 · MLX 安装与运行缺少可复现、离线的依赖边界〔源码〕

安装每次执行 pip --upgrade pip mlx-qwen3-asr[serve]，模型从浮动 main 下载；已有 Python 的查找也只枚举有限固定版本。不同时间安装得到不同运行环境，运行传远端 model ID 且未强制离线。[代码](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelInstallationService.swift#L295)。

推荐与 F28 合并：固定受验证的解释器和依赖锁定文件，模型绑定 revision；本地推理使用已校验 snapshot 路径并启用离线模式。现有 venv 若继续用于开发，安装在新目录并验证后切换，失败不能破坏旧环境。验收：相同 manifest 可重建相同运行环境；断网启动不尝试下载；缺分片能直接定位到待修复模型。

### F33 · P2 · 模型资源状态与下载反馈不完整〔源码、建议〕

运行时可同时保留 Whisper、Parakeet、Qwen 进程；模型切换和空闲未见统一释放策略。下载 UI 只有阶段文字，没有取消、字节进度或续传；“模型已安装”未包含运行时可用性。[服务状态](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/LocalModels/LocalModelRuntime.swift#L49)、[界面](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/DictationSettingsView.swift#L284)。

推荐默认保留当前引擎，非活动引擎在请求结束后释放；内存压力时回收，空闲时间根据实测冷启动与内存成本选取。使用 URLSessionDownloadTask 原生进度、取消与可用的 resumeData，取消不等同于删除已安装模型。验收：连续切换三引擎不累积三份模型常驻；慢网和取消都有确定反馈；内存峰值、冷启动 p95 有前后对照。

### F34 · P2 · 音频热路径和 VAD 应用实测预算约束〔源码、建议〕

2.2.2 已补齐首帧等待、重试和转换错误诊断。仍需评估格式变化时在 tap 锁内重新分配 10 个 buffer、输出 buffer 每次分配，以及固定 RMS/SNR 和 220 ms 连续语音门槛对弱音/短词的影响。不能仅凭这些代码就断言真实录音已掉字。[转换队列](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Audio/AudioCaptureService.swift#L614)、[VAD](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Audio/SpeechActivityGate.swift#L11)。

推荐先测 tap 执行时间、掉帧、首帧和弱音漏检，再将必要分配移出实时回调、复用输出缓冲，按可信语音证据调整门槛。运行中转换连续失败应触发明确的会话恢复状态，不能只写诊断。不要为只有 10 个元素的数组直接引入队列依赖。验收：内置麦、蓝牙、虚拟设备和采样率切换均覆盖；安静短词与背景噪声分开统计漏检/误检，不能靠全面放宽静音门通过测试。

## 数据、设置与界面

### F35 · P2 · 隐私页应展示完整的数据流和保留选择〔源码、建议〕

隐私页目前主要是权限、日志、更新和版本；敏感保护与本地兜底等已有字段缺少对应可操作入口。历史固定保留 90 天/2,000 条，清学习记录不等于清历史或移除已批准词。[隐私页](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/PrivacyDiagnosticsView.swift#L6)、[保留与学习清理](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Persistence/HistoryRepository.swift#L21)。

远端数据也需独立说明：AssemblyAI batch 创建上传与转写任务后没有对应删除流程；Soniox 有删除但失败被忽略。本地清空不能代表供应商数据已清空。建议按服务实际契约提供自动删除/保留选择，清理失败保留有限的待重试资源 ID，不能持久化明文密钥或无限阻塞听写。[远端任务生命周期](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Integrations/Providers/BatchTranscriptionClient.swift#L103)。验收应包括成功、取消及删除失败，不把本地操作的成功提示扩展为远端删除承诺。

推荐显示 ASR、整理、学习分别发送给谁；增加本地历史开关、保留期、暂停学习及按应用排除的明确入口。清理操作准确列出影响对象，提供一致性的 SQLite 在线备份/导出，不直接复制打开的 WAL 数据库；不得把 secure_delete 描述成物理磁盘、备份也不可恢复。目录权限建议显式 0700、文件 0600；本机父级 Library 已为 0700，不能把子文件 0644 单独定性为已发生跨用户泄露。验收：关闭历史后不保存新记录；撤销学习许可后不再发批次；清理与导出范围符合说明。[SQLite WAL 官方说明](https://www.sqlite.org/wal.html)

### F36 · P2 · 无障碍控件语义与桌面布局需要真机验收〔源码、建议〕

很多 Toggle/Picker 使用空 label，视觉上的旁边文字未显式关联；部分图标只在 hover 显示说明。SettingsRow 固定右侧最小 320 pt，窗口最小宽 1000 pt。已有 Reduce Motion、VoiceOver 阶段通告和图标标签，应保留。[共享行](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/ControlPanelComponents.swift#L81)、[通用设置](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/UsageSettingsView.swift#L47)。

推荐给隐藏标题控件保留真实 accessibilityLabel/value，把帮助图标做成可键盘触发的按钮；长内容采用可换行行布局或 ViewThatFits。按 macOS 控件规范验证，不能把移动端 44 pt 当成桌面所有控件的硬性标准。验收：仅键盘和 VoiceOver 能完成设置、纠正、批准与恢复；中英繁体、浅深色、增强对比、减少动态效果、小屏可用。当前未做新版视觉遍历，因此不虚构对比度分数或遮挡结论。

### F37 · P3 · 应用语言与错误、日期格式使用的语言不一致〔源码〕

SwiftUI locale、AppLocalization、自带 String(localized:) 与 NSLocalizedString 混用；一部分错误写死英文，历史日期使用默认 formatted。应用切到英文不保证所有字符串遵循这个设置。[历史页](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/HistoryView.swift#L68)、[统一入口](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/AppLocalization.swift#L14)。

推荐用户可见错误采用错误码加参数，由展示层按 uiLanguage 渲染；动态日期与数字显式使用同一 locale。调试日志维持稳定开发语言。验收：三种语言键集合和格式占位符一致，切换语言后错误、日期、按钮同步，未翻译内容不把原始 key 展示给用户。

### F38 · P2 · Prompt Studio 的测试可能使用旧的已保存提示词〔源码〕

编辑器将修改保存在 draft，测试页提示用户直接用正常听写热键；实际听写读取环境中已保存的 settings.customPrompt。未保存 draft 与真实测试内容可能不同。[编辑与测试](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/VocabularyRulesView.swift#L186)。

推荐测试时构造只用于本次的 settings 副本并填入 draft，输出与原稿并排展示；若暂时只复用正式听写，则测试前明确要求保存，并标出“正在测试已保存版本”。验收：把草稿改成明显不同的规则，测试请求确实携带该版本；测试取消不会覆盖用户已保存配置。

### F39 · P2 · 错误、部分完成和学习进度需要持久且可行动的反馈〔源码、建议〕

胶囊不接受鼠标事件，错误约 2.4 秒后消失；操作错误 5 秒自动消失且最多两行。学习进度仅有待处理数、纠正数、最近分析时间，难以解释“为什么还没学”。更新 UI 只检查 isConfigured，没有使用已有 canCheckForUpdates。[错误呈现](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/ControlPanelView.swift#L97)、[学习进度](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/CorrectionLearningView.swift#L30)。

推荐控制面板保留最近失败及重试动作；胶囊显示简短状态，详情可在历史或诊断页读取。学习显示有效样本、编辑中、待预算分批、下次触发、最近失败原因与重试时间，区分“已识别、已复制、已确认插入”。验收：用户错过短暂通知仍能找回失败原因；长错误能展开；不能重试的状态不显示可点击假按钮。

### F40 · P2 · 切换服务商时模型和输入草稿需要绑定所属服务商〔源码、建议〕

LLM 已有按 provider 记忆模型的机制；ASR 仅特殊记忆百炼，自定义模型名切到其他厂商时可能被沿用。DeferredSettingTextField 在失焦或销毁时提交当前 draft，而 keyPath 始终指向环境中的当前配置，切换服务商时需验证旧草稿是否提交到新配置。[ASR 切换](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/DictationSettingsView.swift#L400)、[延迟提交](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/ControlPanelComponents.swift#L942)。

推荐复用现有 provider→model 字典，草稿携带编辑开始时的 provider ID；切换前保存到原 provider 或明确舍弃，并通过稳定 view identity 隔离字段状态。密钥继续使用 Keychain，不能将其合并进普通配置 JSON。验收：快速切换、尚未失焦、异步密钥加载和失败重试时，不会把模型、地址或密钥写入另一厂商。

## 测试、构建与发布

### F41 · P2 · 测试门禁要覆盖真实风险，并保留硬件测试独立入口〔源码、远端〕

旧 CI 的三项跳过与格式错误已在 2.2.2 后续提交中处理：音频测试使用可注入输入、协调器测试隔离前台应用，AX live fixture 显式跳过。不能把该修复写成“辅助功能已在 CI 真机验证”。现有门禁 floor=128 已明显落后于测试数量，且主要按数量而非关键契约判断。[CI](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/.github/workflows/ci.yml#L68)、[硬件验收](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/docs/testing/microphone-startup-recovery.md#L1)。

推荐保留三层：无权限的确定性单测、协议 fixture/故障注入、显式启动的真机验收。发布依赖共同的必需测试，上传 xcresult 与分模块覆盖；关键场景包括本报告 10 个复现、超时后迟到副作用和打包后模型可用性。测试 host 不应读取生产数据或操作真实桌面。验收：无权限 CI 可稳定运行，硬件项独立记录具体系统、设备、版本及结果；缺硬件证据不能自动打勾。

续审远端结果：当前提交的 [完整 CI 43908886532](https://github.com/NotWizard/Mouthpiece/actions/runs/43908886532) 中 macOS 15、macOS 26 与 lint 成功，Intel 失败；[Release 43908895187](https://github.com/NotWizard/Mouthpiece/actions/runs/43908895187) 成功。[较新的绿色运行 46432531258](https://github.com/NotWizard/Mouthpiece/actions/runs/46432531258) 是 schedule，仅 upstream-smoke 执行成功，其余测试被跳过，不能用来证明 Intel 已修好。Intel 日志明确显示测试 runner 在建立连接前挂起，约 373 秒后失败、exit 65；日志不足以证明具体根因。先隔离并采样测试 host 的 App 启动过程，再决定修复，不归咎于某个未执行到的测试。

### F42 · P1 · Release 与 CI 门禁不一致，且重跑会覆盖已发布资产〔源码、历史事实〕

Release 只跑自己的测试，没有复用 CI 的计数、格式与 Intel 测试门禁。已发布 tag 再执行会 gh release upload --clobber，资产与 appcast 可能在不同时间被替换；没有发布级 concurrency 防止重叠执行。[工作流](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/.github/workflows/release.yml#L40)、[发布步骤](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/.github/workflows/release.yml#L356)。

推荐复用同一 required-check workflow，锁定 tag 对应提交，构建只生成一次内容寻址产物；上传到 draft，验证全部文件、签名、版本、哈希、架构后再发布。正式资产视为不可变，修包递增 patch/build。发布串行化但不取消正在上传的一半流程；Homebrew 更新失败可独立补偿。验收：CI 必需项失败不能公开发布；重跑同版本只校验一致性；模拟半途失败时 latest 不指向缺文件版本。

### F43 · P2 · 保留旧 appcast 条目不能让已升级用户自动降级〔源码、上游〕

发布注释把撤回 latest 后的旧 feed 当成自动回滚，但 Sparkle 默认只选比当前版本新的条目。旧条目可以帮助尚未升级的用户，不能使已安装较高 build 的客户端降级。[注释与合并](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/.github/workflows/release.yml#L127)、[Sparkle 2.9.4 比较逻辑](https://github.com/sparkle-project/Sparkle/blob/2.9.4/Sparkle/SUAppcastDriver.m#L575)。

推荐正常回退采用“旧稳定代码＋更高 patch/build”的修复版本，并明确数据迁移兼容范围；紧急手动降级另给备份与恢复步骤。继续保留 EdDSA，但生成后用对应公钥实际验证下载文件，不能只断言签名字串非空。验收：候选 A→B→回退构建 C 的更新链在两种架构运行成功；篡改包无法安装；旧数据备份可读取。

### F44 · P2 · 正式分发需要明确签名、依赖和支持矩阵〔源码、官方、建议〕

当前使用稳定自签名，能保持指定身份但没有 Apple 公证；验证脚本允许 Gatekeeper 拒绝。App 主程序开启 disable-library-validation，二进制下载固定 hash 是已有优点；模型权重和 MLX 依赖尚未同等固定，第三方许可证需覆盖实际装包内容。[签名](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/scripts/sign-native-app.sh#L1)、[验包](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/scripts/verify-native-artifact.sh#L72)。

个人使用可继续稳定自签名流程；扩大分发时推荐 Developer ID、可信时间戳、notarytool 与 staple，并先验证证书迁移后的 TCC/Keychain 连续性。逐个子组件验证是否需要关闭库校验，避免全局放宽；按产物生成版本、来源、hash 和许可证清单。支持矩阵应由发布包实测产生，包含 macOS 15/26、ARM/Intel 与三种本地模型。验收：干净机器安装、覆盖升级、Sparkle、Homebrew 都用同一候选包测试；签名有效与 Gatekeeper 接受分别报告。[Apple 官方分发与公证要求](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

### F45 · P1 · 更新依赖仍锁定上游已修复的版本〔源码、官方〕

2026-12-03 续查发现，候选 `fcd039f0` 的 `project.yml`、SPM 锁定文件及发布工具统一使用 Sparkle 2.9.4。上游 2.9.5/2.9.6 已补强安装器移动下载归档时的符号链接检查；2.9.6 另修复仅在 root 进程使用 Sparkle 时适用的问题。Mouthpiece 是普通 GUI 应用，不能据此宣称已经受到 root 提权攻击。[上游 2.9.6 发布说明](https://github.com/sparkle-project/Sparkle/releases/tag/2.9.6)、[维护者对适用条件的说明](https://github.com/sparkle-project/Sparkle/discussions/2838)。

推荐在现有兼容分支固定至 2.9.6，同时更新源码 revision、SPM 依赖、项目生成文件和发布签名工具的下载哈希。保留现有公钥、稳定签名身份与更新源；不因升级依赖更换用户信任身份。验收：实际下载 SHA-256 与官方资产一致；完整生产模块和更新 UI 回归通过；双架构候选包中的 framework 版本为 2.9.6，代码签名及更新归档的 Ed25519 验证成功；覆盖安装仍需实包验证。已有 v2.2.3 标签保持不可变，新代码选择下一个 patch，不移动旧标签。

## 2026-12-03 交叉复核补充

- **F07 尚不能关闭。** 候选只在开始、收尾和输出前重查目标，录音期间的 `provider.send` 没有撤销许可机制。补充方案是会话专属的可撤销许可，监听前台应用和控件焦点变化，并在发送前轻量核对前台 PID/Secure Input；检测到变化即停止后续发送、取消会话，禁止恢复路径重新上传或持久化。AX 通知不可用时使用低频、有界复核；不能每帧执行阻塞 AX 查询。异步通知和系统查询存在检测延迟，已发送音频无法撤回，因此不能承诺切换发生的瞬间零泄露。验收需假目标切换、真实密码框与目标关闭三个层次，分别记录检测和发送时序。
- **F08 尚不能关闭。** 限制剪贴板类型及读取后的字节数不能限制延迟供数调用的耗时。读取移到有并发上限的后台工作单元；等待有时限，超时或取消后不写入剪贴板，迟到读取也不触发粘贴。只有成功快照并再次核对 changeCount 后才进入既有写入通路。验收以延迟供数 fixture 证明主线程仍可响应、请求数量有界、用户后来复制的内容不被覆盖。
- **F35 重新打开两个边界。** 当前会话沿用开始时的历史开关，运行中关闭后仍可能保存；设置收紧必须传入会话，并在数据库实际写入前再核对许可与取消，不能只在排队前检查。历史清理又通过只读取健康词条的查询来删证据，损坏隔离 payload 可能永久遗漏；应在清空/删除/保留清理时保守删除无法按来源过滤的损坏词条，同时保留独立词库。合成 marker 必须从所有相关 SQL payload 和新导出文件消失，健康词条与手动词库仍可使用。已经提交的历史不因关开关自动删除，系统备份和物理介质擦除也不在此承诺范围。
- **F37/F39 反馈仍有遗漏。** 学习错误原来只缓存渲染后的字符串，切换语言不会更新；保留错误类型或本地化 key，随语言设置重译，并验证清空后不会复活。输入通路应返回“AX 校验确认”或“仅发送粘贴事件”，把该状态带入胶囊和控制面板的持久反馈，不能用转写完整性的 `completion` 字段冒充输入确认。正常输出、不确定输出和失败分别验证，未经确认的粘贴不显示“已确认插入”。
- **F11 默认模型契约复核。** 当前默认 `claude-haiku-4-5-20251001` 在官方列表仍为 Active，`gemini-3.6-flash` 尚无关闭日期；保持这两个已适配的默认值，不只因更高版本存在就替换。用户账户权限与整理质量仍需真实账户验证。[Anthropic 生命周期](https://platform.claude.com/docs/en/about-claude/model-deprecations)、[Gemini 生命周期](https://aistudio.google.com/docs/deprecations)。
- **F41/F42 证据更新。** 候选 `fcd039f0` 的完整 CI `46705054650` 第二次运行已成功，三个平台各 249 项、无失败和跳过；它不能替代后续源码或正式签名包的验证。旧发布运行没有产物；重跑短暂出现 queued 但零新 job，普通取消和强制取消均返回 HTTP 409。第 5 次 attempt 创建后，2026-12-03 00:18（上海）取消成功，状态为 completed/cancelled。GitHub 官方将持续不恢复的此类状态列为可能需要 Support 清理的异常；本次没有改 concurrency 或减少必需测试。[GitHub 排障说明](https://docs.github.com/en/actions/how-tos/troubleshoot-workflows#canceling-workflows)。

## F04 / F26 补充设计与实施验收

下面保留补充实现规格；现已落地并进入最终本地整合验证，发布及实机边界仍按验收记录跟踪。其余各项继续使用上文逐项推荐方案与执行台账。

### F04：失败录音的显式恢复

1. Coordinator只维护一个限时内存槽，保存原会话ID、PCM、来源应用、完整性标记与到期时刻；UI只拿时长、失败原因和剩余时间。建议默认5分钟、沿用现有约60MB上限，重试不续期，不新增持久录音或恢复数据库。
2. 仅在网络、识别或设备故障且确有语音时保留。静音、零帧、用户取消和隐私撤销不保留；取消、退出、开始新录音、过期或隐私收紧会释放并取消关联任务；识别成功释放 PCM，预览沿用原到期时间。隐私清理必须覆盖idle时的待恢复槽。
3. 提供`retryRecovery(id:route:settings:privacyRevision:)`和`discardRecovery(id:)`；显示具体本地模型或云服务/域名，仅列当前可用、支持整段处理的路由。默认只生成预览，不追加LLM整理、不自动粘贴；用户查看后主动复制再粘贴，或保存到历史。不能隐藏切换到云端的行为。
4. 不复用旧请求令牌、密钥或目的地快照。结合原始来源与最新保护规则、Secure Input、路由权限创建新attemptID；实际提交、分段和结果保存继续复查。失效目的地需重新选择；旧计时器和迟到结果只影响自己的恢复槽。
5. 缺帧、溢出和设备中断标记不能因重试成功消失；这些结果仍为partial，不进入自动学习。固定originSessionID，另记每次attempt；恢复成功不增加独立听写数，重试之间的ASR差异不冒充用户纠正。
6. 验收覆盖TTL不续期、无兜底、拔麦、重复点击、取消/退出/新录音、规则收紧、分段中撤权和迟到结果；断言不新增恢复音频文件、不向未许可路由继续发起请求、partial不升级、清空后不复活。该方案不提供崩溃恢复，也不承诺清除系统换页或远端已收到的副本。

### F26：先建立纠错观测，再验证效果

1. **最小数据基础。** 词条记录稳定身份及收录、停用、重新启用、改名事件，与词库变更同事务保存；现有addedAt仅是候选创建时间。请求记录会话/历史ID、attemptID、提交时间、供应商/模型/语言、ASR或整理阶段、最终采用标记和请求词表版本。版本引用本地快照，记录适配器实际裁剪/去重后构造的词条与传递机制；未携带、被裁剪分别标记。它只证明请求携带，不能证明供应商实际采纳。
2. **有定义的指标。** 补观测起止、完整性和人工确认范围，复用revision/outcome，不复制全文、不保存音频。观测覆盖率＝取得有效最终文本或人工复核的会话数／符合隐私规则且开启学习的完整留存会话数。同词复错率＝之后仍需人工纠成该词的会话数／之后人工确认该词应出现的会话数。疑似误用率＝用户将软件输出中的该词改掉的会话数／完整观察且输出过该词的会话数；语义改写须另行复核，不能直接叫误识别。
3. **不以未知充当正确。** 按会话×词去重，展示n/N；捕获未知、不支持、没有修改都不能算正确。零分母或缺少人工确认显示“数据不足”，不显示虚假的100%。现有original是整理后的软件输出，不是ASR真值。
4. **时间留出与去重。** 按批准时刻冻结比较版本，只评估之后的新听写，排除提词批次和审批证据，并按供应商、模型、语言及整理配置分组。分段、云本地兜底和恢复重试分别留请求记录，但效果指标只计最终采用结果一次；同一originSession不能同时充当训练和独立留出样本。恢复保留原始起点，但处理配置须反映本次实际选择的路径及未执行整理/翻译/替换，而非沿用失败前的配置。
5. **隐私和兼容。** 元数据先留内存，只随获准历史保存。删除历史、保留期和清空学习同步清理关联观测及无引用快照，保留当前手动词库；导出采用相同范围。使用下一版事务迁移，旧批准/请求时间保持未知，不能猜测回填，失败完整回滚，旧客户端明确拒绝新库。
6. **分阶段验收。** 先用合成数据验证词表版本、事件事务、去重、迁移和删除/导出；再验证分母、未知状态、留出边界和小样本展示。最后才开展自愿真人对照。若要报告WER/CER改善，需要参考转写及同录音的词库开关对照，临时音频用后删除；现有纠错日志不能单独证明ASR准确率提升。全程不增加遥测上传或自动长期录音。

## 可精简内容

以下是 Ponytail 复杂度审查的独立结果，收益为估算；不替代上述正确性修复。现有原生栈可以继续使用，不建议为本轮引入 Agent 框架、向量库、通用工作流引擎或 ORM。

- `shrink:` 把大段重复叙述旧审计过程的注释收进现有审计文档，源代码保留当前不变量、平台约束和必要的事故原因。约 100～180 行。重点：[AppEnvironment](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/AppEnvironment.swift#L20)。
- `delete:` 删除没有生产入口调用的 coordinator.warmup，以及仅为该入口保留的 provider warmup/TTL 分支；保持按需连接。约 50～70 行。[warmup 入口](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Core/Dictation/DictationCoordinator.swift#L109)。
- `shrink:` F24/F40 的 provider 名称、模型默认值、凭据账号和能力由一个静态数据表提供，减少 UI 与请求层重复 switch；不引入插件工厂。约 30～60 行。[默认值表](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/ProcessingSettingsView.swift#L256)。
- `shrink:` 只合并语义相同的单次完成锁与超时 gate，资源关闭和取消传播仍在各自调用点。约 20～40 行。[退出 gate](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/App/AppEnvironment.swift#L1057)。
- `delete:` HistorySearch.matches 已无生产调用，测试仍在测试它；移除死帮助函数，将对应行为断言放到真正使用的 SQLite 搜索与日期筛选上。约 15 行。[函数](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/ControlPanel/HistoryView.swift#L289)。
- `native:` ScrollerHider 与 .scrollIndicators(.hidden) 同时存在；先在 macOS 15/26 验证原生修饰符是否足够，只有足够时才移除 NSView 探针。约 35 行，属于条件性机会。[滚动条适配](https://github.com/NotWizard/Mouthpiece/blob/317fcae3b82f5a0a0d442d5974f33b8be4ffd9e4/Native/Sources/Features/Capsule/CapsuleController.swift#L504)。

不删 CredentialStore、RealtimeTranscriptionProvider、ObjC 异常桥、剪贴板恢复或取消防护：它们分别有测试替身、多厂商和平台约束的实际用途。粗估净减少约 300 行，无可确定删除的第三方依赖；实施后用实际 diff 核算。

net: -300 lines, -0 deps possible.（估算，包含条件性项目。）

## 推荐实施顺序与验收

| 批次 | 范围 | 交付条件 |
| --- | --- | --- |
| 1：确定性缺陷与发布阻断 | F10、F11、F15、F16、F18、F24 的重复语句、F27、F28、F30、F41、F42 | 已复现方法的行为断言改为正确输出；Release 不暴露不可用模型；Intel 失败得到明确处理；不允许绕过必需门禁发布 |
| 2：保证录音与输出完整 | F01～F09、F12～F14、F29、F31、F32、F34 | 慢网、取消、迟到 AX、设备中断的故障注入通过；逐条记录数据去向；真实麦克风和跨应用矩阵通过 |
| 3：学习确实能够积累 | F17、F19～F23、F24 的热词、F25、F26、F35、F40 | 50 条批次一次归纳；大型日批次可排空；批准原子生效；可查看实际 ASR 收到的词库；有留出集效果对照 |
| 4：使用反馈与维护成本 | F33、F36～F39、F43、F44、可精简内容 | 下载与错误可恢复；无障碍与语言验收通过；升级/回退演练有记录；精简不减少回归覆盖 |

批次是依赖顺序，不是强制一次改完或时间承诺。例如 F15 和 F27 很小，可先独立修复；F01/F02 涉及并发，必须先做故障注入。每个改动按仓库规则更新 CHANGELOG，发布按用户已确定的 patch 递增约定选择版本，不自动提升 minor。

实现后的关键不变量：

1. 一段录音的本地保留不受网络发送速度影响；非主动取消的已采集语音有清晰的恢复去向。
2. 同一会话至多执行一次确认的外部写入；不确定的 AX 结果不会触发盲目重试。
3. 只有用户最终纠正支持新词；LLM 自己的改写、未经确认的临时输入不能成为正确性证据。
4. 默认按 50 次或按日归纳；正常批次单次请求，预算超限才分成多个有上下文的子批次。
5. 批次、证据 revision、候选和用户批准有一致的提交状态；失败不会丢批次或假成功。
6. 敏感策略覆盖音频、文本、历史、学习及插入；更换输入目的地会重新核对许可。
7. 界面中的模型、热词和平台支持与最终发布包的实际能力一致。

## 复现与覆盖记录

复现命令（仓库根目录执行）：

```bash
bash artifacts/audit-2026-10-05/run-probes.sh
```

脚本编译当前生产方法，仅为无关平台连接提供小型 fixture。模型 fixture 是逻辑大小约 1.67 GB 的稀疏文件，实际占用在初审检查为 4 KB；它不是真模型，也不证明推理可用。所有文件都位于本审计目录。没有运行生产 App、使用真实凭据或编辑真实输入框。

| 场景 | 当前结果 | 对应项 |
| --- | --- | --- |
| 1 条未结束 + 50 条 ready | 选出 0 条 | F16 |
| 原文其他位置已有正确词 | 有效纠正被拒绝 | F18 |
| daily、数量设置 10、100 条长文本 | 仍取 100 条并超出请求大小 | F17 |
| AI→人工智能，输入 OpenAI | Open人工智能 | F12 |
| A→B、B→C，输入 A | C | F12 |
| 两个真实相同的 AssemblyAI turn | 仅保留一次 | F24 |
| Anthropic max_tokens | 接受部分文本 | F10 |
| Gemini MAX_TOKENS | 接受部分文本 | F10 |
| custom + 非 loopback HTTP URL | 静默改成 OpenAI URL | F15 |
| Turbo 安装判定与运行判定 | 前者 true，后者 false | F27 |

2026-12-01 在 317fcae3 上重新编译运行，以上断言全部验证了所述现状；退出码 0 意味着问题复现成立，不代表问题已经修复。SupervisedProcess 两个对照场景正常返回：忽略 SIGTERM 的子进程约 0.214 秒结束，预先取消约 0.001 秒返回。这不证明所有取消时序都正确，因此没有把未经复现的取消竞态列成确定缺陷。编译有一条已有 String(cString:) 废弃警告。

| 模块范围 | 本轮检查内容 | 证据与缺口 |
| --- | --- | --- |
| App、入口、生命周期 | 初始化、恢复、退出、会话持有、语言和更新 | 源码；新旧差异复核；未启动新版 UI |
| AudioCapture、AudioCue、SpeechActivityGate | 设备绑定、首帧、PCM 队列、转换、VAD、媒体暂停 | 源码和现有测试；硬件仍需专项测试 |
| Coordinator、State、Reasoning/Diagnostics 扩展 | 开始/停止/取消、流式事件、兜底、deadline、外部副作用 | 端到端调用链审查；并发问题标为源码风险 |
| Hotkeys、Permission、ObjC bridge | 注册、吞键、释放、系统权限和异常边界 | 源码；TCC、输入法和睡眠恢复需真机 |
| Persistence 全部文件 | SQLite、事务、Keychain、设置迁移、历史、学习 | 生产方法复现及现有用例抽查；没有读取真实历史正文 |
| TextInsertion、CorrectionCapture | AX、焦点、Secure Input、剪贴板、锚点 | 源码；跨应用覆盖率未实测 |
| 全部 ASR adapters 与 ReasoningService | 请求字段、协议终止、分段、热词、错误/限制 | 官方契约、隔离 fixtures；未调用收费云接口 |
| LocalModelCatalog/Installer/Runtime/SupervisedProcess | 安装路径、完整性、服务生命周期、进程/网络边界 | Turbo 与进程复现、锁定上游源码；未下载真实模型 |
| ControlPanel、全部设置页、History、Onboarding、Capsule | 状态、草稿、可恢复性、语言、无障碍语义与布局约束 | 源码审查；不声称新版像素级视觉或 VoiceOver 验收完成 |
| CI、Release、9 个 scripts、project.yml、Info/entitlements | 门禁、双架构、签名、版本、artifact、更新与回退 | 远端 job 结果与源码；未新建 release 或改动证书 |
| 文档、测试和依赖 | 旧审计排除、验收清单、生产调用与测试断言关联 | 11 个测试文件按相关场景抽查；没有用单测数量证明准确率 |

已经具有价值、应保留的设计：Swift 6 并发检查；历史保留与 SQLite 参数绑定；Keychain 凭据；用户许可控制 fallback；纠错默认关闭、批次提取、人工批准；学习批次 revision 校验；原 ASR 保留；SSE 完成检查；稳定签名及更新包 EdDSA；已补充的首帧验证和测试替身。

以上是基线审计结论，不是修复完成声明。2026-12-01 起已按用户授权在当前目录实施；本报告迁入仓库，实施状态、回归与残余验收统一记录在 [执行台账](../plans/2026-12-01-comprehensive-repair.md)。安装中的 App 尚未替换，正式发布仍须通过全部门禁。

续查官方接口确认：AX 原生超时只对指定对象实例生效，不能假定相等对象共享设置；消息无法完成也不提供“写入一定未发生”的事务保证，因此采用分对象超时、写后读回和不确定时不重试。定向键盘事件使用 macOS 10.11 起提供的 `CGEvent.postToPid`，发送前仍核对前台与安全输入；这不等同于获得编辑器的粘贴确认。[Apple AX 超时](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout)、[Apple AX 错误](https://developer.apple.com/documentation/applicationservices/axuielement_h)、[Apple 定向事件](https://developer.apple.com/documentation/coregraphics/cgevent/posttopid(_:))。

测试环境隔离使用 XcodeGen 的 Test action 环境变量，而非依赖 App 启动后才发现 XCTest。更新包签名将使用实际归档 App 中的公钥重新验证，与生成签名时的私钥来源分离。[XcodeGen Scheme 配置](https://github.com/yonaskolb/XcodeGen/blob/master/Docs/ProjectSpec.md)、[Sparkle 更新安全](https://sparkle-project.org/documentation/security-and-reliability/)。
