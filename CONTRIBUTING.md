# 参与灵伙伴社区版

欢迎提交问题、改进与文档。公开仓库不包含个人版入口、私有配置或内部队列，请仅在公开源码目录构建与测试。

## 反馈与诊断

反馈入口：手机「设置 → 日志与更新 → 运行日志」，电脑「设置 → 设备与配合 → 运行日志」。提交前请按 [社区反馈与贡献](docs/guides/社区反馈与贡献.md) 脱敏，不上传正文、账号凭据、私钥或签名配置文件。连接与自建服务问题先对照 [远程连接-手机连电脑](docs/guides/远程连接-手机连电脑.md)。

## 本地构建验证

使用系统 Flutter SDK 与 JDK 17，先以 `--dry-run` 检查命令，再按需实际构建：

```sh
python -X utf8 -B scripts/test_community_build.py
python -X utf8 -B scripts/community_build.py android-debug --dry-run
python -X utf8 -B scripts/community_build.py android-release --dry-run
python -X utf8 -B scripts/community_build.py windows-release --dry-run
python -X utf8 -B scripts/community_build.py windows-installer --dry-run
```

Android 社区发布包只接受独立的 `DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES` 与 `DSH_COMMUNITY_CERT_SHA256`。不要把个人签名、`.env` 或 `--dart-define=LING_PERSONAL=true` 带入构建。

## 代码与许可

- 提交前运行受影响的测试，保持公开入口 `lib/main.dart` 与 `lib/main_windows.dart` 可用。
- 许可与资源声明见 [LICENSE](LICENSE)、[SECURITY.md](SECURITY.md)、[ASSETS.md](ASSETS.md)。
- 依赖来源与第三方声明见 [docs/DSH_GO_LICENSE](docs/DSH_GO_LICENSE) 和 [docs/DSH_GO_THIRD_PARTY_NOTICES.md](docs/DSH_GO_THIRD_PARTY_NOTICES.md)。

先执行 `flutter pub get --enforce-lockfile`，再用 `flutter test --no-pub --concurrency=1 test/core/diagnostics/diagnostic_store_test.dart` 验证本地报告，无需登录。完整运行公开仓内的功能测试可以用 `flutter test --no-pub --concurrency=1`。回归样例使用合成内容，欢迎附上能重现问题的最小测试。

## 提交前的离线检查

在仓库根目录使用 Python 3.12 和 pytest 运行以下两条命令。两项检查都无需模型账号或配对设备。请在 PR 里注明运行结果和没有验证的场景。

```sh
python -X utf8 -B -m pytest scripts/test_diagnostic_reader.py scripts/test_community_build.py -q
python -X utf8 -B scripts/check_doc_links.py README.md CONTRIBUTING.md SECURITY.md docs/guides/社区反馈与贡献.md
```

仓库提供 [GitHub Actions 配置示例](docs/community-checks.yml.example)。默认使用本地检查。
