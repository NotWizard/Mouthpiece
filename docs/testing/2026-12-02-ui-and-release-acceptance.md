# 2026-12-02 界面与发布脚本验收（12-03 追补）

本文记录 2.2.3 候选代码的界面与发布脚本验收证据，关联[完整审计](../audits/2026-12-01-comprehensive-audit.md)和[实施台账](../plans/2026-12-01-comprehensive-repair.md)。它不改变台账中的“待复核／条件项”，也不代表候选版本已发布或远端 CI 已通过。

12-03 候选源码的最新结果：UI/AppEnvironment/输入链路的直接 XCTest 执行 **72 项，通过 72 项，失败 0 项，跳过 0 项**；生成 **33 张原生离屏截图**，并完成一次隔离英文真实 860×640 pt 窗口的顶部及滚动到底部验证。12-02 的发布脚本四类本地 mock 场景全部通过，本次未重复运行。截图生成数量不表示全部布局或交互通过；英文控制面板裁切的复现、修复及回归单独记录。真实辅助功能交互、真实模型调用和签名安装包验收仍按下文边界分别记录。

## 环境与隔离

- 本机实测为 macOS **27.2.1**、Apple Silicon `arm64`，CLT 为 Apple Swift **6.4.2**。生产模块按最低 `arm64-apple-macos15.0` 目标编译。该本机结果不替代远端 macOS 15/26 或 Intel 矩阵。
- 本次完整 `xcodebuild test` 被本机尚未接受的 Xcode 许可阻止，未代用户接受许可。采用 CLT 编译生产模块，并直接链接 XCTest framework 执行真实测试类；它不是 Xcode test-host、xcresult 或 Release Archive 的替代证明。
- 测试使用独立 fixture Bundle ID、隔离 UserDefaults、伪造 SQLite 数据和 `NSPasteboard.withUniqueName()`。没有启动已安装的 Mouthpiece，没有访问生产历史、生产凭据或通用剪贴板，没有请求录音。
- 最终 fixture 执行使用 `env -i`，仅传入最小 PATH 和四个显式变量：`MOUTHPIECE_TEST_HOST=1`、`MOUTHPIECE_UI_FIXTURE=1`、`MOUTHPIECE_DISABLE_UPDATES=1`、指向本地 artifact 的 `MOUTHPIECE_DATA_ROOT`。
- 33 张渲染使用禁止激活的离屏 `NSHostingView`。另一次显式设置 `MOUTHPIECE_VISIBLE_UI_FIXTURE=1` 的验收只显示合成数据窗口，截取它自己的 window ID 后自动关闭；滚轮事件只直接发送给该窗口的详情 `NSScrollView`，不发布系统输入事件。两种模式均强制运行时仅从 fixture bundle 查找，模型缺失不会触发下载或执行模型。

旧文档 [native-release-acceptance.md](native-release-acceptance.md)记录的是 2.0 原生化阶段；其中已勾选的构建、性能和界面项目不能直接作为本次 2.2.3 的证据。

## 自动化测试结果

最新 UI 日志的开始时间为 **2026-12-03 01:56:11（本机日志时间）**，结尾为 `Executed 72, failures 0`。使用 `compile-release-candidate.log` 对应的完整生产模块，包含下述剪贴板隔离、插入结果反馈、隐私规则、捕获收尾与侧栏最小测量修复。12-02 的 54 项和本次布局修复前的 71 项是此前快照，不能取代这次结果。

| 测试集 | 数量 | 验证内容 |
| --- | ---: | --- |
| `UISettingsRegressionTests` | 13 | 原有 9 项设置契约；新增学习错误切换语言后重译且清除后不复活、未确认粘贴持久反馈及新会话清理、泛型超时保留插入结果并取消超时操作、三语真实 NSWindow 内部 split 几何不越出 860×640 viewport |
| `UILearningPrivacyTests` | 5 | 新增排除规则撤销在途捕获和批次；迟到模型结果不入库；已知排除来源不可手工绕过；未知来源复核仅对当前规则有效；普通 shutdown／下一次 receive 仅结束已保存的旧捕获，不导入迟到文本、不扫到其他活跃记录 |
| `UICapsuleIconTests` | 3 | 目标名称立即更新；旧目标与已清空目标拒绝迟到图标；过期图标丢弃；图标 resolver 在后台执行且最多两个实际并发，无积压等待队列 |
| `TextInsertionClipboardTests` | 6 | 慢供数不阻塞 MainActor、超时／取消无迟到写入、保留旧恢复任务、实际在途最多两个且超时不释放槽位、用户复制或新请求不会被旧快照覆盖、提交边界取消拒绝写入 |
| `TextInsertionSafetyTests` | 3 | 读超时后禁止迟到写入、写入已派发后的超时归为不确定、不确定写入不尝试旧 AX 元素重写 |
| `AppEnvironmentTests` | 42 | 原有环境／控件支持逻辑，以及更新状态镜像、错误通道、日期筛选、无过期 AX 回退、不确定写入只尝试一次、安全输入不写剪贴板等回归 |

交叉检查还修正了本地模型可用性回调：权重、运行组件和平台支持必须同时满足；观察其综合就绪状态，因此运行组件或平台状态变化也会更新回调。`testLocalModelAvailabilityRequiresRuntimeAndSupportedPlatform` 在新生产模块上通过，覆盖旧权重但缺运行组件、平台不支持、缺权重及完整就绪四种状态。当前生产调用点未传入该回调，本次修复和验证的是共享控件契约，不将“引导误放行”描述成已发生的真机复现。

预览测试向真实 `previewReasoning` 方法注入处理闭包，断言收到的输入和未保存草稿、临时禁用翻译、成功与取消后的配置不变。它验证请求配置契约，**没有调用真实 LLM**。服务商切换回归与草稿归属测试也不是完整键盘失焦事件回放。

静态检查结果：

- 12-03 三种语言资源均通过 `plutil -lint`；每种 **440 个键**，键集合与 printf 占位符一致。
- 12-02 SwiftFormat 检查 15 个当时文件，`0/15 files require formatting`；这是旧快照结果，不代替追补后的 CI。
- 12-02 SwiftLint 使用 CLT 的 SourceKit 路径后退出码为 0。仍有允许的 warning，包括显式错误类型分派的复杂度；不声称追补代码已完成远端 lint。
- `git diff --check` 通过。

## Intel CI 暴露的图标阻塞问题

上一轮 Intel CI 的取消用例耗时约 832 秒，期间出现 `com.apple.iconservices` 连接 4097 和测试宿主图标读取失败的日志。交叉检查发现，`CapsuleViewModel.setTarget` 在 MainActor 上同步读取 `NSRunningApplication.icon`，系统图标服务阻塞会同时拖住目标更新及录音／取消的主线程工作。日志中的长耗时不被解释为单纯需要放宽测试超时。

已实施的边界是：

- `setTarget` 立即更新目标名称并清除旧图标，显示既有默认图标，不等待系统查询。
- 图标 resolver 在后台执行；共享的独立限制器最多容纳两个实际调用，满额直接保留默认图标，不创建待执行队列。
- 系统同步调用不能由 Swift Task 真正撤销，槽位须等底层返回才释放。500 ms 是结果有效期，而不是“已取消系统调用”的承诺；永久挂起最多占据这两个后台调用槽位，不会因反复超时不断增加线程。
- 后台返回只读 `NSImage` box，未再修改图像；回到 MainActor 后同时检查目标 generation 和结果期限。旧目标、清空目标和超期结果均不可覆盖当前图标。
- 协调器测试通过 `CapsuleController(iconResolver: { _ in nil })` 注入替身，不再因测试宿主图标而访问真实 IconServices。

新增三项测试调用实际生产模型／限制器，并注入受控延迟：20 个请求仅两个进入阻塞 resolver，主线程仍能更新另一目标，释放后槽位可复用；另检查乱序完成、清目标和过期拒绝。三项均通过，取消契约没有通过增加超时规避。

**这份本机故障注入结果不能证明远端 Intel CI 已恢复。** 同一候选提交还需重新运行 Intel 取消用例及完整矩阵；本轮也没有主动调用真实 IconServices 来制造长阻塞。27 张既有页面截图不作为该并发修复的验证依据。

## 界面实现与证据对应

| 审计项 | 已接入的行为 | 本轮能够证明的范围 |
| --- | --- | --- |
| F23 | 显示捕获兼容性、排除／目标变化／过期／检测到输入法组合态等结果，并提供“历史 → 补充纠正稿”路径说明。 | 三语键与实际学习页面渲染。浏览器编辑器、终端和自定义控件的自动捕获仍须逐应用实测。 |
| F26 | 批量批准调用事务接口；已采纳词可停用、恢复；统计读取 SQL 总量；状态筛选支持分页。 | 界面调用控制器接受／停用 API；学习存储回归另验证手动同名词保留与事务一致性。现有统计是操作数量，不是采纳率、重复纠错率、误偏置率或真实准确率改善证据；截图不替代逐按钮交互。 |
| F33 | 模型状态区分运行组件与权重；可用性回调综合权重、运行组件、平台支持；显示进度与取消；无运行组件时不能开始无效安装；可选择已安装的 Whisper 作为云端失败后的本地兜底。 | 真实缺少运行组件的 fixture 状态已渲染；综合就绪四种边界回归通过。下载取消、续传和打包后模型启动应由安装器与产物证据验证。 |
| F35 | 展示 ASR、整理、学习的数据去向；提供历史开关、保留期限、数量上限、应用选择及 SQLite 备份导出入口。受保护／排除应用暂停听写，包括本地识别。 | 隐私页面三语浅深色渲染与应用标识校验。在线备份和各数据出口由存储／协调器回归证明；本轮没有操作真实文件选择面板。 |
| F36 | 隐藏标题控件保留语义标签，帮助图标可作为按钮触发；窄行纵向排列；默认窗口宽 1040 pt，最小宽 860 pt。侧栏内容显式采用已有的 188 pt 最小宽度，防止英文权限说明撑高整个 split。 | 560 pt 详情与三语 860 pt 内部几何已检查；新几何回归在旧模块失败、候选模块通过。英文真实窗口顶部和滚动底部已截图验证。VoiceOver、键盘焦点与减少动态效果仍是现场验收项。 |
| F37 | 按应用选择的语言格式化错误、日期；学习控制器保留错误类型／键，切换语言时重新翻译；未知错误详情限长并脱敏。 | 语言／日期／错误单测与三语资源一致性；真实控制器错误产生后切换语言及清除后的回归通过。不能据此承诺第三方错误正文均已翻译。 |
| F38 | 测试当前未保存的提示词草稿，使用临时设置，支持取消；输入或草稿变化后丢弃旧预览。 | 注入处理闭包验证草稿、设置与取消契约；测试页已渲染。真实服务商处理质量未在本轮检验。 |
| F39 | 操作错误保留至关闭；AX 验证成功与仅发送粘贴事件使用不同结果，未确认粘贴提示保留至关闭或下一会话；部分转写不进入学习；学习按当前规则显示真实可分析数量。 | outcome／超时／持久提示回归通过；`eligible=0, ready=1` 截图中分析禁用且可转到历史复核；opaque 提示没有底层文字透出。数据库 completion 仍仅表示转写完整性。历史关闭时不能承诺总有历史副本。 |
| F40 | 按服务商记忆模型；延迟提交携带原服务商归属；自定义地址在切换后保留；内置服务请求固定自身地址。 | 模型与地址往返、草稿归属回归。交叉审查发现的自定义地址被 OpenAI 请求沿用问题已由请求层修复。 |
| F03/F11/F15/F44 配套 | 部分历史标记、已退役模型提示与默认值按钮、非法地址草稿保留、删除无调用的 `HistorySearch`。 | 对应渲染、设置回归与实际日期筛选测试；SQL 文本搜索由存储测试覆盖。 |

## 33 张离屏截图的范围

每种语言各 11 张：隐私浅／深色 2 张、学习浅／深色 2 张、窄文字处理 1 张、提示词测试 1 张、本地运行组件缺失 1 张、部分历史 1 张、860 pt 控制面板 1 张、粘贴未确认提示 1 张、人工纠正稿 1 张。

12-03 已逐图查看三语 600×600 pt 人工纠正稿：当前规则复核说明、原文、编辑区、取消／保存按钮均可见；简体学习页明确显示允许分析 0／已完成 1，并禁用分析；英文 560 pt 详情能换行显示设置，既有服务商卡片中的长名称使用省略号。英文粘贴提示改为不透明背景后清晰可读。

修复前，英文离屏完整控制面板外层 host 为 860×640 pt，内部 `NSSplitView` 却为 860×1182.5 pt、纵向位置 -271 pt；真实 titled NSWindow 中也复现内部高 1210.5 pt、顶部丢失。因此外层尺寸相等不能证明实际内容完整，扩大 host 或改变截图范围也不能作为修复。失败离屏图保留在 `artifacts/repair-2026-12-03/en-offscreen-before-sidebar.png`。

根因收敛到侧栏权限说明参与最小宽度测量：只有 `navigationSplitViewColumnWidth(min:188)` 元数据，内容自身没有最小宽度，英文换行文本把 split 的最小高度撑大。修复只增加 `sidebar.frame(minWidth:188)`，与原有侧栏规格一致；未添加裁切、未扩大窗口、未隐藏权限提示。修复后 33 图中三语 split 均为 y=0、860×640 pt。新测试构造真实 `NSHostingController`／`NSWindow`，在旧模块得到英文 minY=-271、maxY=939.5 的两个断言失败，在候选模块三语均通过。

最终可见 fixture 使用生产视图和真实 860×640 pt 窗口：顶部品牌、权限说明、六项导航和页头完整可见，未与标题栏重叠。向该 fixture 的详情滚动视图直接发送滚轮事件后，文档高 1587.5 pt、视口高 640 pt、偏移为 947.5 pt，底部 About／Version 完整可见。截图只通过 `screencapture -l <fixture-window-id>` 截取该窗口，未截图用户其他窗口。

第一次正式顶部截图虽然退出码为 0，交叉复核却发现是黑图，故作废；不能把命令成功当作图像有效。只重采顶部，等待 compositor 两秒并调用 `displayIfNeeded`，随后换唯一文件名实际查看。有效顶部证据为 `artifacts/repair-2026-12-03/en-visible-window-860-top-recaptured.png`，1812×1372 像素（含窗口阴影），SHA-256 为 `f357415f2ee6a0a25e1a2d024823e9d87248d2d62143bcbcf9d00e31c95b9b6e`。原底部图保持不变，复核可见 About／Version。此验证证明该英文窗口的可见范围和滚动可达，不扩展为全键盘或 VoiceOver 验收。全部 33 张离屏图生成成功仍不等于每种状态都经过人工交互遍历。

**静态截图只能证明相应状态能够渲染。按钮可见、文案齐全，不等于点击、键盘导航、焦点切换、文件选择、网络调用或完整用户流程已走通。** 离屏窗口处于非激活状态，不能据此判断真实焦点环或激活色彩。离屏 AX 查询仅得到根 group，不能用它声称 VoiceOver 已验收。

## 12-03 输入与学习追补边界

F08 的剪贴板延迟供数放到后台读取，每次在线程内重新取得同名 pasteboard，只返回不可变数据。独立限制器最多保留两个真实在途读取；500 ms 超时或取消只结束等待，底层不返回就不释放槽位。回到提交点重新核对取消、请求 generation、目标、secure input 和 changeCount，再写入。六项故障注入只使用命名测试剪贴板；没有主动阻塞用户通用剪贴板，也没有声称 AppKit 数据供数在分配前具有硬性内存上限。

隐私规则变严会撤销当前观察和批次，迟到结果不提交。旧待分析记录也按当前来源规则筛选；来源未知时，人工保存纠正稿表示允许它在当前规则下参与批次，规则变化后需要重新复核。SQL 统计单独返回 `eligibleReadyCount`，不会把被规则保留在本地的 ready 记录显示成可分析。至少两条合格记录才允许请求，单条自动积累是等待状态；具体批次预算和上下文压缩由学习层测试记录。

本轮真实原生输入框测试一度发现：取消观察后，新的全局取消检查拒绝了 `ready=true` 收尾。修复没有放开取消任务的文本写入；它用独立、500 ms 有界的 owned task 调用 `finishCorrectionCapture(id:expectedEpoch:outcome:)`，只修改已经存储、尚未处理的那一行的 ready／revision／outcome，不插入行、不带入临时文本、不扫到后来的活跃捕获。普通 shutdown 和下一次 receive 等待该收尾；隐私撤销不会触发提取，清空后的 epoch 使旧操作失效。根验证进程在 12-03 01:44:07 完成独立原生 fixture：1 项、0 失败、0 跳过，真实纠正文本和 ready=true 均通过；这只证明该标准原生文本框，不证明浏览器或终端覆盖。

## 发布脚本 mock 与交叉检查

所有 mock 在临时目录中运行，PATH 中的 `git`、`gh` 都是本地替身，使用伪造 SHA 和伪造资产；没有访问 GitHub，没有发布 Release，没有读取签名私钥。

| 场景 | 结果与断言 |
| --- | --- |
| 资产为空／缺少必需文件 | 非零退出；在创建或公开 Release 前拒绝。 |
| 首次发布 | 创建 draft；每件资产上传后下载回读、比对；所有回读完成后才公开。 |
| 已公开且本地资产完全相同 | 成功退出；仅执行 view/download，无 create/upload/edit。 |
| 已公开但本地资产有差异 | 拒绝；无覆盖和其他写入，远端 mock 原件及公开状态保持不变。 |

交叉检查发现并修复了三个问题：发布前缺少资产前置检查、只读取项目公钥而不核对 ZIP 内实际 `SUPublicEDKey`、Intel 缺少执行数量／跳过门禁。当前流程提取两个架构 ZIP 中的公钥，与项目声明比较，再用该公钥验证签名；该源码检查不能替代真实签名产物执行。

已检查 reusable workflow 与并发组：Release 使用全局发布组，调用的 CI 使用 `ci-` 前缀组；tag 运行不会被新 CI 自动取消。mock 没有验证 GitHub token 权限、runner、Actions 服务故障、真实资产下载、Homebrew 更新或 Sparkle 客户端升级。

## 本地命令与证据位置

以下路径均位于本机工作目录 `/Users/mac/Downloads/Projects/AICode/Mouthpiece`。临时辅助脚本、日志、模块、截图和伪造数据统一位于：

```text
artifacts/repair-2026-12-01/   # 辅助脚本、模块、fixture bundle 和截图
artifacts/repair-2026-12-03/   # 本次冻结源码编译、UI/输入日志、Sparkle 依赖
```

这些本地 artifact **不作为源码提交**；本次提交只包含实现、测试源码和本文等文本记录。辅助脚本依赖同目录中已编译的生产模块，属于本次本机验收工具，不能在缺少 artifact 的全新 checkout 中直接运行。

从仓库根目录执行的实际命令：

```sh
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash \
  artifacts/repair-2026-12-01/run-ui-regressions.sh \
  > artifacts/repair-2026-12-03/ui-input-release-candidate.log 2>&1

env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash \
  artifacts/repair-2026-12-01/render-ui-fixtures.sh \
  > artifacts/repair-2026-12-03/ui-render-release-candidate.log 2>&1

# 仅显式验收时显示一次合成数据窗口；先等其他 live AX fixture 完成，避免互抢焦点。
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin MOUTHPIECE_VISIBLE_UI_FIXTURE=1 /bin/bash \
  artifacts/repair-2026-12-01/render-ui-fixtures.sh \
  > artifacts/repair-2026-12-03/ui-visible-window-release-candidate.log 2>&1

# 首张顶部黑图作废后，仅重采顶部，不重复测试或底部滚动。
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  MOUTHPIECE_VISIBLE_UI_FIXTURE=1 MOUTHPIECE_TOP_ONLY_FIXTURE=1 /bin/bash \
  artifacts/repair-2026-12-01/render-ui-fixtures.sh \
  > artifacts/repair-2026-12-03/ui-visible-top-recapture.log 2>&1

env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash \
  artifacts/repair-2026-12-01/release-empty-assets-fixture.sh \
  > artifacts/repair-2026-12-01/release-empty-assets.log 2>&1

env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash \
  artifacts/repair-2026-12-01/release-publication-fixtures.sh \
  > artifacts/repair-2026-12-01/release-publication-fixtures.log 2>&1
```

| 本地证据 | 内容 |
| --- | --- |
| `../repair-2026-12-03/ui-input-release-candidate.log` | 72 项直接 XCTest 的逐项结果与总计 |
| `../repair-2026-12-03/ui-layout-regression-before.log` | 同一新几何测试在旧模块的两个英文越界断言失败 |
| `../repair-2026-12-03/ui-render-release-candidate.log` | 33 张渲染完成记录，以及三语完整控制面板内部几何尺寸 |
| `../repair-2026-12-03/ui-visible-window-release-candidate.log` | 独立真实窗口尺寸、滚动偏移和仅指定该 window ID 的截图结果 |
| `../repair-2026-12-03/ui-visible-top-recapture.log` | 等待 compositor 后只重采顶部的结果 |
| `ui-fixture-data/renders/` | 三语原生截图；同名 AX JSON 仅有根 group，不作无障碍通过证明 |
| `ui-fixture-data/renders/zh-Hans-window-860.png` | 最小宽度控制面板 |
| `../repair-2026-12-03/en-visible-window-860-top-recaptured.png` | 已实际复核的生产候选英文真实 860×640 pt 窗口顶部 |
| `ui-fixture-data/renders/en-visible-window-860-bottom-screen.png` | 同一窗口滚动到底部后的 About／Version |
| `ui-fixture-data/renders/zh-Hant-learning-dark.png` | 深色学习状态、建议和词典 |
| `ui-fixture-data/renders/en-prompt-test.png` | 当前草稿测试入口 |
| `ui-fixture-data/renders/en-local-model.png` | 运行组件缺失提示与禁用安装 |
| `ui-fixture-data/renders/zh-Hans-partial-history.png` | 部分结果提示及历史内容 |
| `ui-swiftlint.log` | lint 结果及保留的 warning |
| `release-empty-assets.log` | 缺少必需资产的前置拒绝 |
| `release-publication-fixtures.log` | 首次公开、相同重跑、差异拒绝三项 mock 结果 |

可随仓库保留的测试入口为 [UISettingsRegressionTests.swift](../../Native/Tests/UISettingsRegressionTests.swift)、[UILearningPrivacyTests.swift](../../Native/Tests/UILearningPrivacyTests.swift)、[TextInsertionClipboardTests.swift](../../Native/Tests/TextInsertionClipboardTests.swift)、[TextInsertionSafetyTests.swift](../../Native/Tests/TextInsertionSafetyTests.swift)、[UICapsuleIconTests.swift](../../Native/Tests/UICapsuleIconTests.swift)、[AppEnvironmentTests.swift](../../Native/Tests/AppEnvironmentTests.swift)和带编译开关的 [UIRenderingFixtures.swift](../../Native/Tests/UIRenderingFixtures.swift)。渲染入口仅在显式设置 `MOUTHPIECE_UI_RENDER_FIXTURE` 时参与编译，不是生产 App 入口。

## 仍需独立验收

1. 仅用键盘和 VoiceOver 完成设置、手动纠正、批准、停用、恢复，以及弹窗焦点返回；检查增强对比和减少动态效果。
2. 在原生文本框、浏览器、终端和常见应用中验证编辑捕获、输入法组合态、目标变化和手动补救；记录具体系统、应用版本及通过范围。
3. 使用真实服务商验证提示词预览和分批学习；使用签名安装包验证模型下载／取消／续传、运行时、离线推理和最低系统版本。
4. 在同一候选提交上完成远端 macOS 15/26、Intel、lint 和发布产物检查，记录真实 Release、appcast、下载校验及客户端更新结果。

这些边界不会因单测、截图或发布 mock 通过而自动变成“已完成”。本轮不修改主实施台账的最终验收状态。
