# Native macOS code-signing runbook

Mouthpiece 没有 Apple Developer ID。所有正式构建必须使用同一张自签名证书，使 macOS TCC 看到稳定的 Designated Requirement，从而在覆盖安装、Sparkle 更新和 Homebrew reinstall 后尽量保留麦克风及辅助功能权限。

## 固定身份

| 项目 | 值 |
| --- | --- |
| Certificate CN | `Mouthpiece Code Signing` |
| Certificate SHA-1 | `DB4FFD2432826CB4DA396D12CD2B3193E51448D7` |
| Certificate SHA-256 | `AD386695155758F30DEDDDCE3A88022E3A74D2B6B60CD368FD0994DE677BA04F` |
| Bundle ID | `com.mouthpiece.app` |
| App name | `Mouthpiece.app` |
| Install path | `/Applications/Mouthpiece.app` |
| Expiry | 2036-05-13 |

预期 Designated Requirement：

```text
identifier "com.mouthpiece.app" and certificate root = H"db4ffd2432826cb4da396d12cd2b3193e51448d7"
```

以上证书、Bundle ID、应用名称和安装路径都不得在普通发布中改变。任何变化都会使 TCC 将新版本视为另一应用。

机器读取的指纹以 `scripts/sign-native-app.sh` 与 `scripts/verify-native-artifact.sh` 的内置默认值为准，`release.yml` 不再硬编码；轮换证书时只需更新这两个脚本的默认值与本表。

## GitHub Secrets

- `MAC_SELFSIGN_CERT_BASE64`
- `MAC_SELFSIGN_CERT_PASSWORD`
- `SPARKLE_PRIVATE_KEY`
- `HOMEBREW_TAP_TOKEN`，或具备 tap 写权限的 `GH_TOKEN`

`scripts/setup-self-signed-cert.sh` 仅用于灾难恢复或计划轮换。日常发布不得重新生成证书。

## Release workflow

`.github/workflows/release.yml` 会执行：

1. 将既有 PKCS#12 导入临时 Keychain 供签名使用；不向系统 Keychain 注入信任根。
2. 构建未签名的 arm64 或 x86_64 Xcode archive。
3. 从内到外签名所有 Mach-O、dylib、XPC、framework 和主 App。
4. 校验证书 SHA-1、SHA-256、所有嵌套代码、`codesign --verify --deep --strict` 和完整 Designated Requirement。
5. 验证 DMG 完整性、目标架构、macOS 15 最低版本、Gatekeeper 评估和隔离数据目录下的启动冒烟测试。
6. 复用完整 CI 门禁，覆盖 `macos-15`、`macos-26` 和 Intel 的必需测试；对签名产物再次执行最低系统和运行时验证。使用 EdDSA 生成 appcast，并用 App 内公钥实际验签，再经草稿上传和下载回读发布 GitHub Release 与 Homebrew cask。公开资产不可覆盖。
7. 删除 runner 上的临时 Keychain 和证书文件。

签名不是 notarization。自签名应用通过 Homebrew 安装时由 cask 移除 quarantine；手动下载后首次打开会被拦截，用户需在「系统设置 → 隐私与安全性」中点击“仍要打开”（macOS 15 起右键“打开”对未公证应用不再生效）。

## 本地验证

```bash
codesign --verify --deep --strict --verbose=2 /Applications/Mouthpiece.app
codesign -d -r- /Applications/Mouthpiece.app 2>&1
security find-certificate -c "Mouthpiece Code Signing" -Z
security find-certificate -c "Mouthpiece Code Signing" -p | openssl x509 -noout -fingerprint -sha256
```

如果 Requirement 出现 `cdhash` 而不是固定 certificate root，必须停止发布。ad-hoc 签名会在下一次更新时改变身份并导致权限重新授权。

## 数据格式升级前备份

设置由 `SettingsRepository` 保存到标准 UserDefaults（`com.mouthpiece.app`），历史、学习和词库位于 Application Support。只复制后者不能称为完整的升级前状态备份。

1. 先验证新包的版本、架构、签名和运行时，确认旧包仍可取得；然后正常退出正式 App，确认 `/Applications/Mouthpiece.app/Contents/MacOS/Mouthpiece` 已停止。不得在仍录音时强行替换。
2. 在仓库和公开发布产物之外建立仅本机可读的备份目录，目录权限为 `0700`、数据文件为 `0600`。复制完整的 `~/Library/Application Support/Mouthpiece`；另执行 `defaults export com.mouthpiece.app <备份目录>/preferences.plist`。不读取或打印偏好正文，不导出 Keychain 密钥，不改动模型缓存。
3. 确认备份中的数据库可通过只读 `PRAGMA integrity_check`，偏好文件可解析；记录版本、时间和文件摘要到同一私有目录。没有执行这些步骤前只能标记“待备份”。若必须在线备份数据库，使用已有 SQLite backup API，不直接复制仍有写入的 WAL 数据库；跨设置和数据库的一致升级备份仍在 App 退出后完成。
4. 使用已验证的同证书候选包覆盖安装，保留原路径和 Bundle ID。启动后核对实际进程对应的可执行文件、版本和权限状态，再进行录音与输入验收。
5. 新数据格式不能直接交给旧 App。需要手动回退时，先退出 App 并另存升级后数据，再成套恢复旧 App、Application Support 和偏好导出；恢复前确认会丢弃备份时刻之后的新记录。普通更新回退继续采用更高 patch/build 的修复包。
