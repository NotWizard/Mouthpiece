# 词库操作、学习许可与构建隔离追补验收

基线 `82627ee3122c0aa60dc15979d7c2e4505fbcb0e2`；本批最初候选为 `2.2.5 / 20205`，正式验证反馈后追补为 `2.2.6 / 20206`，未移动旧标签。本轮处理审计续审的六项残余，继续使用真实纠错、约50条或按日批次，不增加单条提取、默认音频留存或遥测。

## 实际失败反例与修复

| 路径 | 修前证据 | 修后行为及验收 |
| --- | --- | --- |
| 手动词库 | 生产 `saveDictionary` 连续添加 Alpha/Beta，输出只有 Existing/Beta；`residual-fixes/dictionary-old-snapshot.log` | History actor 在事务内读取最新词库后应用增改删；快速新增、陈旧显示列表期间批准、重名/过期目标、真实写入失败与停用事件均有回归 |
| 编辑界面 | 实际生产小节、原生字段编辑和公开AX按钮动作：保存失败清稿，dirty草稿仍能全部收录；`vocabulary-editing-red.log` 两个失败断言 | 7项真实控件测试全过；等待保存、失败保稿、数据库锁时防双提交、201候选分页和单条批准均读回真实数据。窗口不可见、不激活，不替代完整App键盘或VoiceOver |
| 分析许可与重试 | 源码确认模型关闭后旧分析仍可提交，统一内存冷却不能限制重启后尝试 | 11项新学习用例通过；等待凭据时撤权零请求，继续本地采集；已提交尝试保守计数；提交前取消返还预算；永久错误暂停、暂态最多3次，退避300/900秒；人工或相关配置修改恢复 |
| 重试状态持久化 | 新增清理语句曾使历史已删但旧epoch未轮换，拒删metadata trigger实际触发失败；`residual-fixes/retry-cleanup-epoch-red.log` | 恢复历史删除成功后立即轮换epoch。预算仅存样本ID/revision、安全错误类别、配置摘要与时间；事务写前/提交前校验许可，拒绝旧代次/旧revision；相关删除与成功批次清理预算 |
| 远端删除账本 | 4个真实文件反例产生22个失败断言；不可读的150字节账本被旧代码替换为2字节空数组 | 缺失文件才视为空；损坏/不可读保留原文件，reserve/retry/persist统一拒绝未知状态，修复后恢复。cleanup与既有授权集合18/18；`cleanup-ledger-recovery/frozen.log` |
| Python隔离 | 补两处 `-I` 后，PyInstaller子进程仍受错误PYTHONHOME影响并失败；旧入口还可加载合成外部模块 | 脚本子环境清理PYTHON配置，再逐次 `-I`。同一污染完整冻结成功、合成marker未执行、无遗留进程；保留原QWEN解释器选择变量，不改用户shell或系统Python |

上表 artifact 路径均相对 `artifacts/repair-2026-12-04/`。测试只使用临时数据库、合成文本、测试密钥和隔离数据根；未打开或更改真实用户历史、偏好、剪贴板及正式App。

## 真实运行时与源CI

- `scripts/verify-qwen-http.py` 使用锁定上游 `create_app` 和实际ASGI请求，12种授权/Origin/方法组合通过；未启动lifespan，模型session仍为空。
- 同一污染环境冻结耗时51.6秒、峰值进程树RSS约363MiB；仅为本机记录，不是性能承诺。冻结后27个Mach-O依赖/架构/最低系统声明检查通过。
- 新冻结体使用既有0.6B缓存只做一次离线合成识别，实际发布smoke的无token、外部/null/空Origin、POST及OPTIONS断言通过。没有重下载权重；这仍不是正式证书签名或macOS15实际运行证据。
- 证据和对应源码SHA-256见 `artifacts/repair-2026-12-04/python-isolation/verification.json`。
- 每个非tag的macOS26源CI都执行真实冻结和依赖检查，不下载模型权重；正式Release仍保留签后推理和最低系统检查。最初路径方案的9种Git场景虽通过，但不能证明前一轮运行时改动已完成验证，后续真实CI反馈暴露此遗漏，最终移除了路径判断。约52秒的已测冻结时间不足以支持引入缓存状态或跨运行追踪机制。

## 整合与交叉检查

root编译完整69个生产Swift文件并记录快照SHA；供应商/运行时113项、既有界面91项、学习/存储/协调器161项均通过。首次新UI fixture漏带生产图标导致1项失败，已补入真实资源重新通过；该失败日志保留，没有改测试断言或产品图标。

新增用例共33项：词库/重试持久化11、学习许可/重试11、真实UI7、删除账本4。完整CI要求423项普通用例，独立live AX不计入该门槛。各局部集合有交叉，不把它们简单相加当作全量执行数；最新完整矩阵仍须远端回读。

前端独立检查root的事务/缓存/成功语义；后端检查运行时清理和构建隔离；运行时检查root的CI条件和重试持久化，并发现清理代次顺序问题，root用失败反例修复。三语资源533键及占位符一致；三语离屏布局已逐一查看，root另检查英文/简体图，未把离屏图写成前台或无障碍全流程通过。

上一候选CI `47183036792` 的Intel390项和Release编译通过；两个ARM任务未获得hosted runner后被平台取消，官方annotation明确容量约束。它不能证明本批423项已通过，也不是本批源码失败。后续继续新提交完整矩阵、正常签名Release、最低系统与资产回读，再执行升级前备份和本机安装。真实输入矩阵、硬件/弱音、长期词库效果和完整更新/回退演练仍按总台账保留。

## 5442dd2c 的远端反馈与界面等待追补

CI `47202355336` 的macOS15实际执行423项，只有忙碌保存用例的清空断言失败（测试约0.111秒），其余422项通过。该测试先等 `dictionaryWords` 发布，却在调用方清理草稿和SwiftUI更新之前立即读取文本框。根代理与前端独立核对调用顺序后，将等待改为字典正确、fresh AX文本框为空且恢复可编辑；相同的改名/还原路径也等待实际界面结果。保留两秒预算、最终断言、测试数量和产品代码。

追补后本地7项真实控件测试全部通过，忙碌保存单项另在10个全新进程重复通过。日志为 `residual-fixes/ui-commit-boundary-all.log` 与 `ui-commit-boundary-repeat-*.log`。这些本地证据仍不能替代新提交的三平台完整CI。

该运行最终为failure：Intel实际423/423、失败/跳过/预期失败均为0，且Release编译通过；macOS26和lint未取得hosted runner，被平台取消并明确标注容量约束。macOS15的测试失败与这两个基础设施取消分别记录，未将Intel绿色扩大为整体通过。完整日志在 `residual-fixes/ci-{macos15,intel}-47202355336.log`。

## 8135ddd3 的入口反馈

CI `47205469845` 的macOS15和Intel均423/423，原界面失败已转绿，Intel Release编译通过。第二次attempt保留成功结果、仅重试未完成任务，lint通过；macOS26在前置检查直接调用Git模式0644的 `build-qwen-runtime.sh` 时Permission denied，未开始实际冻结或测试。正式发布链的同一脚本一直通过Bash调用，现将CI入口对齐，不变更脚本源码或Git模式。日志在 `residual-fixes/ci-macos26-47205469845-attempt2.log`；已逐项检查其它CI/Release直接调用脚本的Git可执行位，未发现第二个同类入口。

独立Agent从 `git archive 8135ddd3` 导出运行时源码和必要脚本，保留0644权限；旧CI原文入口再次Permission denied，新CI原文两行通过，耗时52.015秒、峰值树RSS375.14MiB。实际执行无模型HTTP、冻结、CLI help与27个Mach-O检查，源码摘要及权限未变，没有模型下载、推理或遗留自有进程。完整证据在 `artifacts/repair-2026-12-04/ci-qwen-entrypoint/`。这证明调用方式修复，不替代下一提交的hosted完整矩阵。

发布上传任务选择Intel的依据另见 `artifacts/repair-2026-12-04/publish-runner-evidence.json`。本机Rosetta执行三个固定Sparkle工具的Intel切片成功，生产验包脚本交叉编译Intel后通过有效/篡改签名验证；新临时签名私钥仅在内存，没有更换发布身份。ARM构建/测试/最低系统和发布依赖保持原样，最终仍须实际hosted流水线与公开资产回读。

## 当前候选完整CI通过

`7730601e050686960d3444abc93a59b55a7a3292` 的 [47210471231](https://github.com/NotWizard/Mouthpiece/actions/runs/47210471231) 已completed/success：三个平台各423/423、无失败/跳过/预期失败；Intel Release编译和全部静态检查通过。macOS26日志明确记录固定解释器安装、真实ASGI检查、Qwen冻结完成及27个Mach-O校验成功。生产和测试源码由此次完整矩阵覆盖，发布准备仅整理文档元数据。对应日志已保存为 `residual-fixes/ci-{macos15,macos26,intel,lint}-47210471231.log`。正式签名/最低系统/安装仍是后续独立门禁。

## 正式验证暴露的停止时序前提

Release `47212302989` 的Intel在423项中失败1项，断言为停止流程必须进入processing；其它文字保留、partial、无插入/重复检查均未报错。该测试将总停止预算压到100ms，却未确认请求已到LLM就开始等待固定延迟响应。

后端独立复核确认，watchdog在stop入口启动，而recoverableText写入之后、processing之前仍有跨主线程读取。仅在忽略副本中加入一次150ms的finalizing目标读取延迟，链接原模块重现两种历史设置都为 `preparing→recording→stopping→finalizing→failed→idle`，HTTP请求数0；只有processing断言失败，数据不变量均通过。证据为 `.build/stop-deadline-diagnosis/injected-delay.log`。这揭示隐藏前提，不声称远端实际执行轨迹已由其完整还原。

该候选未构建、签名或发布，v2.2.5标签保留。后续2.2.6用同步进入屏障与可控测试时钟修正验收，保留生产120秒预算及全部业务断言，不用删断言或反复重跑掩盖问题。

最终测试先等watchdog挂起、实际HTTP入口及processing，再显式触发同一超时失败路径；只有failed后的idle满足收尾屏障。迟到响应保留入口时的client，锁外调用回调并断言实际调用次数为1；这只证明URLProtocolClient回调已调用，不声称Foundation或LLM消费了取消后的字节。独立前端代理复核了这两处屏障、续体仲裁、幂等释放及清理，全部原有业务断言保留。

最终目标测试在20次重复中均通过；同一150ms前置延迟副本也通过，两种历史设置均到达processing、HTTP请求数1、failed后idle。完整69文件生产模块分别以DEBUG和x86_64优化Release编译通过，两个编译快照与当前源码逐项摘要一致；Release未定义DEBUG且不含测试时钟符号。证据在 `.build/stop-deadline-fix/` 的 `source-hashes.json`、`repeated-target.log`、`injected-delay-green.log` 及两份 `compiled-source-hashes.json`。SwiftFormat 0/99需改，SwiftLint 0错误/121警告；版本与diff检查通过。新支持文件不增加测试方法，完整CI仍要求423项。

最终测试体的71项本地协调器回归全部通过（`coordinator-71.log`），仅按既有本地隔离规则排除通用剪贴板用例；该用例仍留在完整远端CI，未删除或跳过。新候选的三平台完整矩阵及正式发布尚待执行，不以局部结果代替。


## 2.2.6 源码门禁完成

`bdb44b04c46f4e31b1579c017f20f425c5651786` 的 [CI 47218441196](https://github.com/NotWizard/Mouthpiece/actions/runs/47218441196) 已 completed/success。macOS15、macOS26、Intel各423/423，failed/skipped/expected均为0；Intel Release编译、静态检查及Qwen真实冻结/依赖检查通过。原停止超时用例在Intel实际通过。日志位于 `.build/stop-deadline-fix/ci-{macos15,macos26,intel,lint}-47218441196.log`，另保留本地重复、延迟反例与交叉复核证据。发布准备只整理CHANGELOG及验收文档，Native、测试、脚本、工作流和项目配置保持该已验提交一致。

按2.2.6/20206进入常规Release，旧标签保持不变。此处仅确认源码门禁，不表示正式签名、最低系统、公开资产或本机安装已完成。
