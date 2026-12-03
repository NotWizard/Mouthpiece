# 失败录音恢复与词库观测验收

本轮承接 F04、F26。记录以下证据时，远端基线为 `1ae17112`，以下是提交前冻结候选的本地验收；本地编译与回归不能替代发布、签名包或真实准确率验证。2026-12-03 重新 fetch 后基线与 `origin/main` 为 0/0。

## 设计依据与可解释边界

2026-12-03 重读供应商原始文档：

- [Google Cloud adaptation 文档](https://docs.cloud.google.com/speech-to-text/docs/adaptation-model)明确说明，增强偏置可能减少漏认，也可能让未说出的词出现在结果中。因此本项目同时观察后续仍需纠正与疑似词语误用，而不只累积词库大小。
- [Deepgram keyterm 文档](https://developers.deepgram.com/docs/keyterm)要求多个词使用独立参数，提示词存在预算，接收参数也不表示每个词都被正确理解。归因在适配器构造实际字段后、最后一次授权检查之后记录；数据库不把全局词库直接当成请求词表。
- [Deepgram confidence 文档](https://developers.deepgram.com/docs/confidence)说明高置信度不保证某条文本的低错误率，跨供应商置信度也不能直接比较。本实现不把置信度、没有修改或 LLM 自行润色当成人工正确答案。

这些是采取保守观测设计的依据，不是本项目准确率已提升的证据。要衡量 WER/CER 或词库带来的因果收益，仍需要有参考稿的同批音频及一致设置下的词库开关对照。

## 已实现的链路

失败录音只保留一个内存槽，五分钟不续期。重试由用户明确选择当前可用本地模型或云目的地，使用当前凭据和权限；成功先显示预览，复制和保存分别操作。设备中断依旧是部分结果。取消、新录音、退出、到期及隐私收紧清除槽位，旧结果和旧通知不能覆盖新会话。

学习归因按原始会话、请求 attempt、实际请求字段和词条稳定身份记录。重试保留原始开始时间与清理代次，不成为新的训练后样本。仅明确采用的完整请求进入对应分组，云端可变词表 ID 的内容版本不能确认时保留未知。数据先留内存，只有获准的历史保存才在同一事务中写入元数据；关闭学习和清空学习分别阻止迟到记录继续落库。

复核入口要求用户明确选取原稿与最终稿的范围，再选择正确、需要纠正或有意改写；不默认选正确，不自动匹配同一句中的第一个同名词。有意删除使用用户实际确认的空选区位置。捕获离开输入框、取消或遇到输入法组词时，仍可保留已存稳定纠正，但不会据此推断完整观察。

指标展示原始 n/N。观察覆盖与人工片段核对不等于整段准确率；词条复错的分母只来自明确核对该词应出现的样本。训练来源、批准前录音、不完整或未采用请求被排除。词语位置无法可靠对齐时单独显示未知。

## 冻结候选的本地验证

| 验证 | 结果 | 证据（`artifacts/repair-2026-12-03/`） |
| --- | --- | --- |
| 完整生产源码 Swift 6 编译 | 成功；构建后无更新的生产源码 | `compile-release-candidate.log` |
| 学习、存储及协调器完整隔离集合 | 161/161，0 失败 | `learning-recovery-metrics-final.log` |
| 服务商、运行时与请求归因 | 91/91，0 失败 | `provider-profile-regressions-final.log` |
| UI 与 AppEnvironment | 82/82，0 失败/跳过 | `ui-recovery-metrics-final.log` |
| 音频与输入安全 | 30/30，0 失败 | `audio-safety-recovery-metrics-final.log` |
| 最后恢复配置分组追补 | 恢复专项 16/16，0 失败 | `recovery-profile-regressions-final.log` |
| 独立原生输入框插入→编辑→捕获 | 1/1，0 失败/跳过，0 模型调用 | `live-correction-recovery-metrics.log` |
| 迁移、指标与隐私边界子集 | 47/47（包含在161内） | `f26-storage-metrics-tests.log` |
| 大词表合成规模 | 2000会话×100词、未改输出，Debug约5.01秒 | `f26-scale-final.log` |

161项完整集合之后，仅追补了恢复结果的处理配置分组：保留原起点/代次，使用本次真实目的地及未执行整理/翻译/替换的配置，不再沿用失败前配置。针对这次追补重编完整模块并重跑恢复16项与服务商/归因91项。其余组件源码未变化，沿用相应验收证据。

集合存在重叠：恢复16、存储47均包含在161内，音频集合与UI有3项输入安全重叠，不把重复运行相加。合计361项不同的普通本地用例，另有1项独立live AX；本地不执行真实Keychain/通用剪贴板两项，完整CI应执行363项且不得跳过。364个声明用例中，CI仅排除独立live AX入口。

恢复专项使用真实 BatchTranscriptionClient 加合成 HTTP 500→200，第二次切换自定义目的地：请求保留同一原始归属，只有成功恢复被采用，显式保存前没有新增历史或自动纠正样本。实际HTTP字段与记录快照逐项对照；授权撤销不会产生提交记录。

UI新增10项包含真实SQLite→AppEnvironment→人工范围复核→统计更新，以及没有纠正样本、仅有恢复上下文时的显式清空。旧的正常取消误报已复现并修复。三语各518键，键与占位符一致，21张新增状态图及2个真实SwiftUI弹窗已检查，唯一最终图集在`ui-recovery-metrics-final-images/`。父窗口860×640，复核弹窗680×700、恢复弹窗620×620，实际可用屏1920×1050；本机底部按钮可达，不外推更小屏幕或VoiceOver。原英文父窗口/中文弹窗的失败截图单独保留为`en-*-sheet-before-locale-fix.png`。

规模优化前同一2000×100词样本运行2分18秒仍未完成。现在未改文本跳过不必要对齐，单次报告复用匹配器；纯统计在历史actor外执行、可取消，返回前复核数据库仍打开且代次/变更数未改变。5.01秒仅是本机Debug合成样本，不能当成全平台性能承诺。

SwiftLint为0错误（99条警告），SwiftFormat全仓通过；actionlint、版本校验与diff检查通过。所有验证使用隔离数据目录、合成文本与`env -i`；没有使用真实云凭据或上传用户录音。原生AX由测试代码在一次性输入框中设置合成修正，不冒充真人打字或输入法验收。

## 独立反例与兼容验证

- 清空历史后的旧请求：原代码实证 `epochUnchanged=true / metricsRecreated=true`；修复后旧代次不再写回上下文，新会话的新代次仍可保存。前后日志为 `f26-clear-review-probe.log` 与 `f26-clear-review-probe-fixed.log`（均在 `artifacts/repair-2026-12-03/`）。
- 重复词的位置：原稿与最终稿都是 `Foo Foo` 时，第一处错误配对到第二处曾被接受；又曾在用户明确删除第一处后误报第二处被删。现在原样文本要求同一范围，人工确认约束后续对齐，未确认的重复位置保留未知。前后日志为 `f26-alignment-review-probe.log` 与 `f26-alignment-review-probe-fixed.log`。
- 真实旧客户端降级防护：从精确提交 `1ae17112034d354e17269f4534d37837b1a8dbeb` 提取未改动的 schema 3 客户端源码，打开合成 schema 4 库时明确拒绝，主库前后 SHA-256 相同。严格的“无新辅助文件”附加条件**未通过**：SQLite 打开这个 WAL 格式库后生成 0 字节 WAL 与 32 KB SHM，独立脚本如实以退出码 2 结束。此结果只能证明该样本拒绝旧版访问且未改写主库，不能宣称完全没有文件副作用。见 `schema4-previous-v3-rejection.log`、`schema4-old-client-source-manifest.txt`。

## 当前仍在验收

上述恢复/观测批次提交为 `65719ab3e81f393d0f3e1a5ee1aa61a1e74f7415`，[CI 47137430914](https://github.com/NotWizard/Mouthpiece/actions/runs/47137430914) 已通过：macOS 15、macOS 26、Intel 各 363/363，失败/跳过/预期失败均为 0；Intel Release 编译与 lint 成功。2026-12-04 重新 fetch 后本地与远端一致。正式双架构签名产物/最低系统检查与本机安装回读仍待完成；没有发布新的 v2.2.4，也未替换本机正式 App。

## 2026-12-04 再次交叉复核与追补

真实键盘红证据确认，复核文本区是 first responder、选区/词条/结果有效、默认保存按钮已启用时，Return 未保存；让保存按钮获焦后 Return 才保存。生产追补将无修饰 Return 交给同窗口现有默认动作，增加递归和 busy 保护。原有修饰键继续交给 AppKit；不宣称所有带修饰键的 Return 都不会提交。

`hidden-default-action-verified.log` 使用真实 NSWindow/NSButton 验证生产文本区 Return 会执行 target/action 一次；禁用按钮不执行，busy 目标不写入。前后 visible/key/active 均为 false。这不是原可见 SwiftUI Sheet 的完整键盘绿证据，后者仍等待前台测试时段。原红证据为 `keyboard-acceptance-separated-probe.log`；未实际取得前台的其他 probe 不计验收。

F25 追加真实服务的同步竞争测试：阻塞 A 请求，依次交付 B/C 后放行，旧实现日志 `f25-latest-desired-red.log` 只有 A，修复后的 `f25-latest-desired-green.log` 为 A→C。背景设置是权威目标，旧听写只查询自己的快照；不能反向改写新词库。新目标/空词库/换密钥使旧提交许可失效，可变远端 ID 更新前使旧摘要失效；状态事件有单调序号，取消的 actor 调用不能覆盖新目标或 observer。

F35 追加远端删除的有界策略：新上传前为 AssemblyAI 预留 1 项、Soniox 预留 2 项，总容量 256；每轮最多 16 项、最多 3 轮，失败项轮转，成功或 404 才删除。超过容量的旧记录仍保留，不通过丢 ID 伪造清理。独立生产源码验收 14/14（新增 9 项加已有隐私 5 项），见 `artifacts/repair-2026-12-04/migration-cleanup/acceptance-frozen.log`。保留边界：收到资源 ID 后再发生磁盘故障时只能维持内存待删；响应中未取得 ID 的远端资源也不能声称已删除。

应用集成会在词库、FunASR 模型、凭据及本地/云主路径改变时刷新或撤销同步。只有云主路径选择百炼 FunASR 才上传该远端词表；本地主路径的云兜底采用 batch 内联词表，即使允许云兜底也不额外同步 FunASR 资源。测试使用可注入的内存凭据和隔离 HTTP，不触碰真实 Keychain。界面仅显示远端配置是否就绪，失败保留本地词库并可重试；不保证上一个远端版本仍未被服务端修改。

统一重编后，生产源码无更新文件；服务商/运行时/隐私 **109/109**，UI/应用集成 **91/91**，均 0 失败。学习/存储/协调器 **161/161** 同轮通过；随后只有 F25 取消入口守卫修改，已重编并复跑前两组。SwiftLint 0 错误、105 条警告，SwiftFormat 0/93 文件需改，actionlint、版本及 diff 检查通过。日志为 `compile-vocabulary-cleanup-final.log`、`provider-vocabulary-cleanup-final.log`、`ui-vocabulary-cleanup-final.log`、`learning-vocabulary-cleanup.log`（在 `artifacts/repair-2026-12-03/`）。

这批追补完整 CI 门槛为 390，含 391 个声明用例中除独立 live AX 外的全部用例。新提交仍须取得自己的完整矩阵，不能沿用 363 项的上一提交结果。真实跨应用输入、麦克风、VoiceOver及长期个人词库效果继续按总台账独立记录。

最终两处收口另行留证：本地主路径即使允许云兜底也不上传 FunASR 资源，完整重编及 UI/应用集成 91/91 通过（`compile-vocabulary-routing-final.log`、`ui-vocabulary-routing-final.log`）；从阻塞同步切回已就绪账户不再重复更新远端资源，真实反例 `f25-cache-return-red.log` 先失败，最终重编与 provider 109/109 通过（`compile-vocabulary-cache-final.log`、`provider-vocabulary-cache-final.log`）。未改组件保留上述证据，最终完整矩阵仍执行全部 390 项。

新增同步状态三语离屏图在 `ui-vocabulary-status-final-images/`，root 已实际查看英文与简中，状态、重试按钮及换行正常；这三张 560×380 pt 状态图不替代完整窗口或 VoiceOver 验收。三语资源各 525 键。

## 候选 91a13ae8 的远端反馈

[CI 47154772613](https://github.com/NotWizard/Mouthpiece/actions/runs/47154772613) 已完成且整体失败。Intel 与 macOS 26 均实际执行 390 项，失败集中在 `testRemoteVocabularyRetryButtonExistsOnlyForIdleAndFailedAndInvokesAction`：按 NSView 子树查找 `NSButton` 得到 0 个，随后 unwrap 和未等待的 expectation 继续失败。其余用例通过，包括全部词表同步和远端清理回归；不能把整个矩阵标绿，Intel 的后续 Release 编译也未执行。

本机 macOS 27 的隐藏窗口曾找到具体 NSButton，但这不能证明其他系统上的 SwiftUI 使用同一底层视图。追补将使用真实 hosting view 的公开无障碍语义与动作来验证按钮，保留四种状态、是否启用及一次动作的行为要求；不跳过用例或降低 390 项门槛。

macOS 15 的 `runner_name` 为空、没有步骤，结论为 cancelled。检查注释明确报告多次未取得 hosted runner，并提示 macOS arm64 容量限制；它没有执行测试，不能作为代码失败或通过的证据。lint 成功。原始日志为 `ci-intel-47154772613.log`、`ci-macos26-47154772613.log`。后续修改仍须新矩阵验证。

追补只修改测试：在该真实 SwiftUI 行的 fixture 上局部设置公开的 [accessibilityEnabled](https://developer.apple.com/documentation/swiftui/environmentvalues/accessibilityenabled)，读取公开 children/role/label/enabled/press。完全未启用辅助语义的隐藏 hosting view 只能提供根组，不能以空树证明按钮不存在；现在四种状态都先等待真实状态文本出现，再检查按钮。idle/failed 分别得到正确名称的 AXButton，press 实际执行一次；syncing/ready 的状态文本存在且按钮为零。窗口始终 invisible、非 key、非 main，没有改系统设置、激活应用或创建替代 NSButton。

定向用例 **1/1** 通过，日志 `artifacts/repair-2026-12-03/vocabulary-accessibility-final.log`；root 独立复跑 UI/应用集成 **91/91**，日志 `artifacts/repair-2026-12-04/ui-accessibility-regressions.log`。该文件 SwiftLint 零错误、SwiftFormat 与 diff 检查通过；生产源码未改变，CI 门槛仍为 390。此证据验证的是合成辅助语义，不替代真人 VoiceOver 或原复核 Sheet 的前台键盘验收。

## 修正后完整矩阵

提交 `2fa870c840504b0b1bbbf4c0ab93da5129b7d49b` 的 [CI 47160924120](https://github.com/NotWizard/Mouthpiece/actions/runs/47160924120) 已整体通过：macOS 15、macOS 26、Intel 各 **390/390**，失败、跳过和预期失败均为 **0**；Intel 独立 Release 编译与 lint 成功。三个平台的原始日志均已回读到 `artifacts/repair-2026-12-04/ci-*-47160924120.log`。公开辅助语义用例在三个平台实际通过，不能据此扩展为 VoiceOver 或前台键盘验收。
