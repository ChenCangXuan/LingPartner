# 参与灵伙伴社区版

欢迎提交问题、改进与文档。公开仓库不包含个人版入口、私有配置或内部队列，请仅在公开源码目录构建与测试。

## 第一次参与

不写代码也能帮忙。你可以补充复现步骤、核对配对说明，或在别人的 PR 下说说自己在哪个平台试过、结果如何。请尊重对方的时间，围绕具体表现讨论，不公开他人的个人信息。

| 想做什么 | 从哪里开始 |
| --- | --- |
| 遇到问题、想改变已有功能、想分享新用法 | 先查[已有议题](https://github.com/ChenCangXuan/LingPartner/issues)和[正在进行的修改](https://github.com/ChenCangXuan/LingPartner/pulls)。有相同问题就补充信息，否则[选择反馈类型](https://github.com/ChenCangXuan/LingPartner/issues/new/choose) |
| 想找一件可以动手的事 | 看[适合第一次参与的任务](https://github.com/ChenCangXuan/LingPartner/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22)或[欢迎帮忙的任务](https://github.com/ChenCangXuan/LingPartner/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22)。没人接手时留言说明打算做什么，就可以开始 |
| 改错字、修链接、补独立测试、修复范围明确且不改变约定的小问题 | 可以直接发 PR。没有相关议题时写清原来的问题即可 |
| 新增功能、改变默认体验，或涉及配对、权限、存储、双端协议、发布和大范围重构 | 先开 Issue 说明场景、希望改变的行为和需要保持兼容的地方。等维护者确认范围和验收方法再写代码 |
| 怀疑有漏洞或数据泄露 | 直接[私密报告](https://github.com/ChenCangXuan/LingPartner/security/advisories/new)，请先看[安全说明](SECURITY.md)。普通 Issue、PR、草稿 PR 和评论都对外可见 |

有人在做时，先问能否一起测试或分工。中途需要暂停，留一句进展就好。若连续两周没有消息，维护者会先留言询问，再等一周仍无回复时可重新开放任务。欢迎带着已有进展回来。

维护者会把可以开始的事标上 `help wanted`，写明范围和完成条件。适合第一次参与的会再加 `good first issue`。需要更多信息、有人接手或暂缓时，维护者会在原议题说明，暂时移除招募标签。

## 从自己的副本提交修改

1. [Fork 公开仓库](https://github.com/ChenCangXuan/LingPartner/fork)，把自己的副本克隆到本地，从最新的 `main` 新建分支。一次 PR 解决一个问题。
2. 用虚构内容复现问题。按下表验证，推送到自己的分支。在 GitHub 选择「Compare & pull request」，目标选 `ChenCangXuan/LingPartner` 的 `main`。想先听意见可以开草稿。
3. 有对应的 Issue 就附上链接，说明用户能看到的变化、实际做过的检查和需要帮忙验证的地方。使用 AI 辅助时，请逐项核对改动，确保自己能解释结果、复测并继续处理反馈。请勿批量投递未经核对的结果。
4. 仓库负责人会在原讨论中写明下一步，并决定是否合并。需要修改时，在原分支继续提交即可。合并表示改动进入社区源码，安装包和发布进度另行说明。暂不采用时会说明原因。

想长期帮忙，可以在参与过的议题中说说你愿意持续关注的部分，例如 Android、Windows 或双端连接。从帮另一个人复现问题、复核修改开始，无需仓库写入权限。

## 根据改动选择检查

| 改动 | 提交前请做 |
| --- | --- |
| 只改文档或表单 | 检查链接、示例或表单内容。文档检查命令见下文，无需搭建手机和桌面构建环境 |
| 脚本和诊断样例 | 运行下方两项离线检查，并补上受影响的用例 |
| 应用代码 | 运行离线检查和受影响的 Flutter 测试。界面改动请说明入口、操作、结果和返回是否正常 |
| 涉及多端或数据迁移 | 说明新旧版本如何配合、失败时如何恢复和需要复核的端。高风险部分由另一人复核后再合入 |

无需为普通贡献申请签名、使用真实账号或付费调用模型。缺少设备时写明还需在哪端验证什么。维护者可在合并前安排补测。

## 提交前的离线检查

在仓库根目录使用 Python 3.12。测试需要先安装 pytest。两项检查都无需模型账号或配对设备。仅检查文档时，执行第二条命令，并在末尾补上本次改动的其他文档路径。请在 PR 里注明运行结果和没有验证的场景。

```sh
python -X utf8 -B -m pytest scripts/test_diagnostic_reader.py scripts/test_community_build.py scripts/test_community_review.py -q
python -X utf8 -B scripts/check_doc_links.py README.md CONTRIBUTING.md SECURITY.md docs/guides/社区反馈与贡献.md .github/pull_request_template.md
```

## 提交后会看到什么

[社区检查](.github/workflows/community-checks.yml)在 PR 的 Checks 区域显示离线测试和仓内链接结果。首次投稿可能需要等待批准。检查通过只表示这些项目通过，应用行为和设备兼容性仍需按改动验证。

[自动初审](.github/workflows/pr-feedback.yml)会在非草稿 PR 下留一条评论。非文档改动涉及至少 20 个文件或增删合计至少 800 行时，它会建议拆分。锁文件、常见生成文件和纯重命名不计入该规模。缺少验证说明时，请补充实际运行的命令、复现步骤和结果，或写明未验证的场景。修改原说明或推送新代码后，机器人会重新核对。这些提醒不决定是否合并。

## 反馈与诊断

反馈入口：手机「设置 → 日志与更新 → 运行日志」，电脑「设置 → 设备与配合 → 运行日志」。提交前请按 [社区反馈与贡献](docs/guides/社区反馈与贡献.md) 脱敏，不上传正文、账号凭据、私钥或签名配置文件。连接与自建服务问题先对照 [远程连接-手机连电脑](docs/guides/远程连接-手机连电脑.md)。

## 需要构建时

用 [README 指定的工具版本](README.md#自行构建)准备相应平台的环境。先以 `--dry-run` 检查命令，再按需实际构建：

```sh
python -X utf8 -B scripts/test_community_build.py
python -X utf8 -B scripts/community_build.py android-debug --dry-run
python -X utf8 -B scripts/community_build.py android-release --dry-run
python -X utf8 -B scripts/community_build.py windows-release --dry-run
python -X utf8 -B scripts/community_build.py windows-installer --dry-run
```

制作 Android 社区发布包时只接受独立的 `DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES` 与 `DSH_COMMUNITY_CERT_SHA256`。不要把个人签名、`.env` 或 `--dart-define=LING_PERSONAL=true` 带入构建。

## 代码与许可

- 提交前运行受影响的测试，保持公开入口 `lib/main.dart` 与 `lib/main_windows.dart` 可用。
- 许可与资源声明见 [LICENSE](LICENSE)、[SECURITY.md](SECURITY.md)、[ASSETS.md](ASSETS.md)。
- 依赖来源与第三方声明见 [docs/DSH_GO_LICENSE](docs/DSH_GO_LICENSE) 和 [docs/DSH_GO_THIRD_PARTY_NOTICES.md](docs/DSH_GO_THIRD_PARTY_NOTICES.md)。

修改应用代码时，先执行 `flutter pub get --enforce-lockfile`，再用 `flutter test --no-pub --concurrency=1 test/core/diagnostics/diagnostic_store_test.dart` 验证本地报告，无需登录。完整运行公开仓内的功能测试可以用 `flutter test --no-pub --concurrency=1`。回归样例使用合成内容，欢迎附上能重现问题的最小测试。
