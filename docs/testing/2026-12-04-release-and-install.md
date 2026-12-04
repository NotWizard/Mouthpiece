# 2.2.6 正式发布与本机升级验收

> 2026-12-04 范围更正：用户已取消全面扩展目标，后续仅保留性能/资源优化和原有功能的体验、正确性修复。2.2.6 已撤回为草稿；失败录音恢复、词库效果观测/逐词核对、额外数据管理界面及连续焦点阻断不再属于实施范围。以下为历史记录，不是继续开发授权。精简后的发行版本为 2.2.3，最终状态以 CHANGELOG 和正式 Release 为准。

版本 `2.2.6 / 20206`，标签固定于 `5a0b29276e6453c85c69a7e4e7188d78fdc8d843`。生产、测试、脚本、工作流与项目配置和完整源码CI提交 `bdb44b04c46f4e31b1579c017f20f425c5651786` 一致；后续提交只整理说明与验收记录。旧候选标签未移动。

## 已完成的发布门禁

- [源码CI 47218441196](https://github.com/NotWizard/Mouthpiece/actions/runs/47218441196) 三平台各423/423，无失败、跳过或预期失败；Intel Release编译、静态检查、Qwen前置冻结与依赖验证通过。
- [正式Release 47220512917](https://github.com/NotWizard/Mouthpiece/actions/runs/47220512917) 第二次attempt最终success。第一次的三平台测试及Intel编译通过，但lint因ARM容量不足、从未取得runner而取消；仅重试未完成任务，成功验证保留。
- ARM与Intel的稳定证书签名包均在macOS26完成实际启动和包内运行时推理；随后同一产物分别在macOS15 ARM/Intel通过。Whisper与Parakeet覆盖两架构，Qwen覆盖ARM，包含认证、Origin拒绝、私有IPC及离线合成语音。它们证明包可运行，不证明用户真实语音准确率提高。
- 本地独立静态验包比较ZIP与DMG内的完整App树、文件内容、权限与符号链接。ARM两份2411个条目一致，Intel两份194个条目一致；所有App Mach-O分别46/19个符合架构与最低系统声明，运行时子目录分别40/13个依赖闭合。两架构签名、版本、许可证与稳定指定要求通过。

签名身份继续使用既有稳定自签名证书，SHA1为 `DB4FFD2432826CB4DA396D12CD2B3193E51448D7`，不是Apple Developer ID公证；没有更换身份或向系统添加信任根。

## 公开资产回读

[v2.2.6 Release](https://github.com/NotWizard/Mouthpiece/releases/tag/v2.2.6) 已公开，非草稿、非预发布。九个资产均重新下载，大小及SHA256与GitHub资产摘要相符；六个包/清单文件与独立验证过的Actions候选逐字节摘要一致。

| 资产 | SHA256 |
| --- | --- |
| ARM ZIP | `9c9d21a0243d73e8c0be4c4532542f18d9104bd3cb4bb4dfbf41f91ae4c00358` |
| ARM DMG | `e87731073fca023e58174f190f60a1fb42491dca15ed7a00ddfb898972c4c0bb` |
| Intel ZIP | `1a350681a1ea6efd893611639d2287123b0384d37f83fc08c4f9a18895dccac3` |
| Intel DMG | `693f9ebc33443980f7f8b5ae99b5d72055d8ca18940264508391f0dda9e7796d` |

两份appcast首项均为2.2.6/20206、最低macOS15.0，URL与字节数正确；使用各自包内公钥的独立Ed25519验证通过。实际 `releases/latest/download/appcast-{arch}.xml` 内容与已下载资产一致。Homebrew cask为2.2.6，两架构DMG摘要均匹配。

旧Electron更新桥的完整下载也接受当前128位hex SHA512：历史v1.4.0–v1.4.8锁定的electron-updater6.8.3/builder-util-runtime9.5.1官方包经SRI校验，实际下载代码有[hex兼容分支](https://github.com/electron-userland/electron-builder/blob/electron-builder%4026.4.0/packages/builder-util-runtime/src/httpExecutor.ts#L477-L510)；公开ZIP/DMG的SHA512与大小已重算匹配。其[跨启动缓存](https://github.com/electron-userland/electron-builder/blob/electron-updater%406.8.3/packages/electron-updater/src/DownloadedUpdateHelper.ts#L120-L160)及差分路径偏好Base64，可能重新下载或回退完整下载；后续常规发布可统一Base64，不修改本次不可变资产。原生2.2.2及2.2.6使用Sparkle，不读取该YAML。本轮未执行旧Electron到原生的实际安装迁移。

## 实际升级与数据验证

正常退出旧App后，已在仓库外的私有目录备份旧App、完整Application Support和UserDefaults导出；目录0700，个人数据文件0600，备份数据库只读完整性检查及偏好解析通过。仅安装已验证的公开ARM包，保留安装路径及Bundle ID，启动后确认实际进程指向该新可执行文件。

界面实际显示2.2.6，麦克风与辅助功能仍为已授权。数据库从既有版本迁移到4，完整性检查通过；全部既有设置、规范化词条和保留范围内每条历史的原有字段均逐项比较一致。启动清理遵循旧版已经存在的90天/2000条规则，完整升级前数据仍留在私有备份；未改用户保留策略或学习开关。

实际点击新版“立即检查”后，Sparkle显示“您使用的就是最新版！Mouthpiece 2.2.6是当前的最新版本”，已正常关闭该提示；这证明当前App的真实检查更新入口，不冒充安装较高版本或回退演练。

正式安装包的签名Whisper组件另复用已校验的Turbo缓存和既有合成音频，完成唯一一次实际识别及六项认证/Origin拒绝检查。组件正常退出；首次普通端口重绑报EADDRINUSE后，以连接拒绝、无LISTEN及SO_REUSEADDR重绑独立确认无遗留服务，没有重复识别掩盖首次探测。证据在 `v2.2.6-signed-turbo/`，只覆盖当前macOS27.2.1的签名组件，不覆盖macOS15 Turbo或App全流程。

个人历史、偏好正文、实际词条、备份路径与进程信息不进入Git或公开产物。机器可读安装证据只在本机ignored artifacts中保存。

## F29 真实卷容量补验

在自有64MiB HFS+稀疏镜像中执行生产安装入口，未填满系统盘。真实卷总容量67,067,904字节，可用65,495,040字节；系统ImportantUsage接口实际返回0，生产查询按既有逻辑回退到filesystem free并取得正确值。Turbo默认需求3,340,000,000字节，安装明确报空间不足，HTTP请求与URLProtocol探测均为0；隔离数据根仅新增空cache，无模型或断点文件。

容量值、阈值、下载闭包及FileManager均未替换，仅URLSession用于拦截和计数网络。复用的DEBUG/enable-testing模块与当前69份生产源码摘要一致，模块未被重编或修改；这证明当前生产源码在真实小卷上的行为，不冒称签名App下载交互或所有文件系统的可清理空间语义。root独立检查了连接方式、摘要及结果。

镜像物理占用约10MiB，执行0.567秒；核对自有device与镜像归属后卸载，临时目录和镜像均已删除。没有访问用户缓存、数据、凭据、麦克风、云账户或正在运行的App。详细证据在本地 `f29-real-capacity/REPORT.md`、`verification.json`、fixture源码及命令日志。

## 证据与剩余条件

本地证据根为 `artifacts/repair-2026-12-04/`：`v2.2.6-public-verification.json`、`v2.2.6-install-verification.json`、`v2.2.6-candidate/validation-{arm64,x64}/`、`legacy-feed-format/`、`f29-real-capacity/` 与 `f31-signed-lifecycle/`。正式构建、最低系统及publish日志在 `.build/stop-deadline-fix/release-*-47220512917*.log`。验证辅助脚本自身曾遇到临时路径别名及codesign可选参数写法错误；修正后完整验包通过，早期失败记录保留，不能称为包的签名失败。

发布和本机安装已完成；实际用户语音、跨应用捕获、VoiceOver/完整键盘流程、硬件/弱音与长期留出样本效果仍按执行台账保留。备份已验证，不等于已在真实用户数据上演练回退；也未用合成语音替代准确率验收。

## F31 签名组件生命周期补验

复用与69份当前源码匹配的DEBUG模块，在自有Fixture.app中强制开启实际bundle containment与稳定证书SecStaticCode校验，执行从公开ARM ZIP复制且字节/签名未改的Whisper组件。已实际探测的优化Release模块未启用testability，不能用于本fixture；未因此重编生产模块或绕过校验。该验证不等同于正式Release父App、macOS15或主App端到端运行。

- 并发请求：在真实签名服务返回成功健康响应后暂存该响应，第二请求收到生产并发操作错误，仅存在一个服务PID；放行后完成唯一一次合成识别并清理。
- 端口占用：只占用生产范围中的首个空闲端口，真实服务选择另一端口；独立lsof确认原监听仍由测试父进程持有，未收到连接，没有占满端口段。
- 停止后迟到成功：保持外层Task未取消，调用生产stopAll，再交付已取得的真实HTTP200/status=ok响应。实际client交付计数为1；Task仍isCancelled=false但以CancellationError结束，未开始推理，服务及状态记录未恢复。
- 进程身份：owner确已退出，目标为自建且PID/执行路径都正确的sleep进程；只改错start身份时目标存活。将同一记录改回真实start后，同一子进程被正常回收，排除记录本身无效导致的假通过。

首轮Swift fixture退出0，但外层SO_ACCEPTCONN探测在本机返回ENOPROTOOPT，整个首轮未记为成功；其Task.cancel及未计数迟到回调也没有被用作代次守卫的直接证明。原始记录完整保留，随后仅补stop-only路径及lsof监听检查，没有重复识别或进程身份场景。

累计3次Tiny加载、1次合成识别；两个fixture均有180秒、6GiB RSS、至少20%系统可用内存与nice10限制，均未触及限额。自有进程、监听及临时目录已全部清理，用户App、设置、数据与缓存未访问。root从原始事件复核汇总，并重新核对69份源码、模块及公开归档摘要。详细证据见 `f31-signed-lifecycle/assessment.json`、`REPORT.md` 与初始/补验记录。
