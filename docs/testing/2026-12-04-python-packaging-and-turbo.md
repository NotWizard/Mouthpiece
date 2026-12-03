# 固定解释器、Qwen 请求边界与 Turbo 验收

本轮承接 F27/F28/F30/F32/F33/F41/F44。`v2.2.4` 标签仍指向 `9ee4c55fbd010075353ea0dd22c764d5121447c5`，未移动；修复候选为 `2.2.5 / 20205`。

## 发布失败的确切阶段

[Release 47165273120](https://github.com/NotWizard/Mouthpiece/actions/runs/47165273120) 的三平台验证各 390/390，通过且无失败、跳过或预期失败，Intel Release 编译和 lint 也通过。两个架构随后都在 `actions/setup-python` 获取 3.12.13 时失败，尚未导入签名身份、构建安装包或公开发布。日志在 `artifacts/repair-2026-12-04/release-build-{arm64,x64}-47165273120.log`。

重新读取 [Actions 版本清单](https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json)，3.12.13 和 3.12.16 均没有 Darwin 条目。[Python 官方说明](https://www.python.org/downloads/release/python-31216/)指出 3.12 已进入仅安全修复阶段，后续发行只提供源码；本次选择安全维护版本 3.12.16，而非回退到旧二进制版本。

## 固定且隔离的构建解释器

使用 [python-build-standalone 20261201](https://github.com/astral-sh/python-build-standalone/releases/tag/20261201) 的 immutable 发行：

| 对象 | SHA-256 |
| --- | --- |
| ARM64 install_only_stripped | `36a3944fac60849b70a557f7b3ae6bbe71ffd8776a903b836e9517067de83f65` |
| x86_64 install_only_stripped | `67787e702e1deee0e5b718668371b122ae3df669298890c47a5a1b03874b1607` |
| 固定源码归档 `f629dd15aab2fc16cfaf0ac089b620702e08d379` | `dc643a45ece505079eed54dcb805ec6c7e23e41f3a1a7dd11595b12cdf9f75d7` |

`scripts/install-build-python.sh PREFIX ARCH` 仅安装到指定隔离前缀，校验下载后再解包并原子移入。公共下载忽略用户 curlrc；stdout 仅返回解释器路径。已验证两种架构解释器可运行、CPython 3.12.16、OpenSSL 3.5.10；ARM 的 load-command 最低系统为 11.0，x64 为 10.15。它们分别通过 11 个 Mach-O 的架构/依赖/最低系统检查，x64 本机执行使用 Rosetta，不冒充原生 Intel 或真实 macOS 15 启动。

安装故障验证覆盖二进制及源码坏 SHA 在解包前拒绝、临时目录清理、同前缀幂等不再下载、错误架构和未知既有前缀保持原内容。stripped 包不含全部基础库许可证，因此额外取得固定源码归档的许可证清单；14 个由完整发行 PYTHON.json 引用的文本与官方完整包逐字节相同，Qwen 冻结包带入该清单、来源和 CPython 许可。

源码 CI 的三个测试平台、正式构建、最低系统验包与定时上游检查均使用同一解释器安装入口，避免只到正式发布时才检查解释器可用性。Swift 测试门槛仍为 390。

## Qwen 冻结与 HTTP 保护

保留既有 hash-locked 依赖，以新解释器实际重新冻结 Qwen；27 个 Mach-O 的架构、依赖和 macOS 15 load-command 检查通过。真实缓存 0.6B 权重完成离线合成识别，资源预算未触发，测试进程已清理；这不是正式证书签名包或真实最低系统运行证据。

验证还发现：锁定上游服务在持有正确临时 Bearer 时允许外部 Origin，原始证据为 200；无 token 仍为 401，不能据此声称网页可无凭据读取。launcher 只在 `serve` 路径包装公开的 `create_app`，保留原 CLI、配置校验和模型 lifespan，添加 Origin 纵深保护。修后外部、`null`、空 Origin、上传 POST 与 OPTIONS 均拒绝；无 Origin 的合法认证识别继续成功。对应断言已进入实际发布 smoke。

完整结果及已测试源码摘要在 `.build/python-packaging/verification.json`，修复前结果保留于 `qwen-origin-before.json`。root 已核对源码摘要及两架构 helper 的实际执行。没有改动系统 Python、用户模型目录、Keychain 或正式 App。

另复制新冻结体，按当前发布脚本的 helper entitlement 做 hardened ad-hoc 验证：27 个 Mach-O 的 strict 签名与 runtime flags 均回读通过，主入口仅使用既有 disable-library-validation。签后离线识别、Origin/认证断言、依赖与最低系统 load-command 再次通过，原始冻结体摘要未变；记录在 `.build/python-packaging/hardened-verification.json`。没有生成或替换证书，这仍不代替正式证书或真实 macOS 15 验收。

## 模型容量与 Turbo

固定 Qwen [0.6B](https://huggingface.co/api/models/Qwen/Qwen3-ASR-0.6B/revision/5eb144179a02acc5e5ba31e748d22b0cf3e303b0?blobs=true) / [1.7B](https://huggingface.co/api/models/Qwen/Qwen3-ASR-1.7B/revision/7278e1e70fe206f11671096ffdd38061171dd6e5?blobs=true) 清单分别有 10/12 个文件，合计 1,880,619,678 / 4,703,114,308 字节。显示大小改为 1.9/4.7 GB，空间预检采用这些固定总数并保留原来的两倍余量，解决原 1.2/3.4 GB 低估；不宣称已有实时 Qwen 字节进度。

Turbo 在 `.build/turbo-acceptance` 中通过生产安装器实际下载 1,624,555,275 字节，独立 SHA 与固定值 `1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69` 一致。安装判定与运行层 modelAvailable 从 false/false 变为 true/true，使用正确的 `ggml-large-v3-turbo.bin`，未借用错误别名。生产 `LocalModelRuntime` 实际完成合成识别，停止后 running=false，模型仍可用。

首轮识别的监视器漏掉了 Foundation 创建到另一进程组的子进程，其整树内存证据作废并原样保留。按父子链和 PID/启动身份修正后再验，峰值整树 RSS 3.28 GiB、最低系统可用 45%，无遗留自有进程；没有修改原 F33 直接启动运行时的有效记录。Turbo 使用 DEBUG 生产模块和 hardened ad-hoc helper，后续仍须正式签名组件复验。完整日志和仪器说明位于 `artifacts/repair-2026-12-04/turbo-acceptance/`。

## 本地整合检查

新版本完整生产模块编译通过；供应商/运行时/隐私集合 109/109，包含模型容量边界。Qwen 大小常量已独立核对固定清单总和。actionlint、ShellCheck、shell/Python 语法、项目生成、版本和 diff 检查通过。ShellCheck 0.12 另发现三个提前 grep 退出的 pipefail 竞态，已改为完整捕获命令输出后匹配；失败仍拒绝通过，未执行证书生成或更换。正式签名包和新提交的完整 CI 仍待后续结果。
