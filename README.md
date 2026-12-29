![灵伙伴 LingPartner](docs/images/lingpartner.svg)

# 灵伙伴 · LingPartner

手机上记下一句话，电脑上接着做。灵伙伴把对话、清单、提醒和交办进度放在一起，支持 Android 和 Windows。

**[观看 48 秒短片](https://chencangxuan.is-a.dev/LingPartner/)　·　[下载 MP4](https://github.com/ChenCangXuan/LingPartner/raw/refs/heads/main/docs/lingpartner.mp4)　·　[查看连接指南](docs/guides/远程连接-手机连电脑.md)　·　[提交问题](https://github.com/ChenCangXuan/LingPartner/issues/new?template=bug_report.yml)　·　[参与开发](CONTRIBUTING.md)**

[![观看灵伙伴产品演示，河畔换书会](docs/images/film-cover.jpg)](https://chencangxuan.is-a.dev/LingPartner/)

## 从一场换书会说起

周六要办一场换书会。走到公园西门，你想起还得看看推童车能不能通过。在手机上记下待办，回到电脑再看场地、志愿者和雨天方案的进度。等手机收到更新后的安排，可以对照两个版本，再把修改意见发回电脑确认。

- **手机随身用**。记录待办、查看安排、接收电脑上的成果。配置手机直连后，电脑离线时也可以使用已配置的模型。
- **电脑跟进工作**。配对自己的设备，查看交办进度、需要决定的事项和交付材料。使用外部执行工具时需要自行安装并授权。
- **反馈由你决定**。运行日志保存在自己的设备上。可以把一段技术记录发到配对电脑。需要请社区帮忙时，先预览单独生成的公开报告，再自行决定是否附在 Issue 里。

这里发布社区版源码。模型、语音和远程连接服务由使用者自行配置。首次体验建议先在 Windows 上构建桌面端，再构建 Android 端并完成配对。

## 自行构建

本机使用 Flutter 3.47.7、Dart 3.13.5、JDK 17 和 Python 3.12。Android 需要 Android SDK 和 JAVA_HOME，Windows 需要 Visual Studio C++ 桌面工具链，制作安装程序需要设置 INNO_SETUP_ISCC 指向 Inno Setup 6。先运行 `flutter pub get --enforce-lockfile`。构建脚本只使用系统 `flutter` 命令，不读取 `.env`，不引入个人定义，也不上传产物。若源码树存在 `lib/main_owner.dart`，实际构建会被拒绝。

```sh
python -X utf8 -B scripts/community_build.py android-debug --dry-run
python -X utf8 -B scripts/community_build.py android-release --dry-run
python -X utf8 -B scripts/community_build.py windows-release --dry-run
python -X utf8 -B scripts/community_build.py windows-installer --dry-run
```

Android 首次实际构建自动获取并校验 [sherpa-onnx 官方 AAR](android/app/libs/SHERPA_ONNX_PROVENANCE.md)。已有官方文件可附加 `--speech-aar "D:/downloads/sherpa-onnx-1.12.14.aar"` 离线构建。三项依赖通过校验后可重复使用，且已从 Git 跟踪范围排除。首次用 IDE 前先运行一次 Android 构建脚本。

去掉 `--dry-run` 才会实际构建。官方源码的反馈入口指向本仓。分叉项目可以附加 `--issue-repository owner/repo`，将公开反馈仓库写入 `--dart-define=LING_ISSUE_REPOSITORY=owner/repo`。

Android 独立签名发布需要两个独立参数，均不能使用个人版签名与证书指纹：

- `DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES`：仓外独立签名配置绝对路径。
- `DSH_COMMUNITY_CERT_SHA256`：该签名证书的 64 位小写十六进制 SHA-256。

Windows 社区版先执行 `windows-release`，再执行 `windows-installer` 生成 Inno 安装包。默认只构建，不上传。

## 连接与反馈

手机连接配对电脑与自建外出服务的配置见 [远程连接-手机连电脑](docs/guides/远程连接-手机连电脑.md)。提交问题与参与协作见 [社区反馈与贡献](docs/guides/社区反馈与贡献.md)。

反馈入口：手机「设置 → 日志与更新 → 运行日志」，电脑「设置 → 设备与配合 → 运行日志」。请附带复现步骤，可选附诊断报告，不要包含正文、密钥或签名文件。

## 源码与许可

- 代码许可与素材来源见 [LICENSE](LICENSE)、[ASSETS.md](ASSETS.md)，安全反馈见 [SECURITY.md](SECURITY.md)。
- 可使用原图标构建、调试和提交 PR。产品名称、字标、应用图标与自制伙伴标识另有[品牌使用说明](assets/licenses/Brand.txt)。独立发布改版请更换名称与标识。
- 协议与传输依赖的来源及第三方声明见 [docs/DSH_GO_LICENSE](docs/DSH_GO_LICENSE) 和 [docs/DSH_GO_THIRD_PARTY_NOTICES.md](docs/DSH_GO_THIRD_PARTY_NOTICES.md)。
- 贡献方式见 [CONTRIBUTING.md](CONTRIBUTING.md)。
