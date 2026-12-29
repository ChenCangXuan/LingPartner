# 素材、品牌与第三方许可

[灵伙伴源码许可](LICENSE)随源码和应用分发。根目录与应用内项目许可采用同一公开署名。第三方作品沿用各自声明。

## 产品标识与协作

灵伙伴、LingPartner、DSHPartner 的名称和标识权利由原权利人保留。项目自制的字标、应用图标、通知图标、品牌脸谱与伙伴身份图标见 [品牌使用说明](assets/licenses/Brand.txt)。社区可以保留原有标识参与开发、构建、测试、提交 PR 和原样分享。另行发布独立改版时请使用自己的名称、图标与识别图形。如实说明来源与兼容性不受影响。代码的修改和分发继续遵循代码许可。

| 范围 | 来源及使用 |
| --- | --- |
| `assets/brand` 的两份字标、`app_icons` 和 `leads` | 项目自制。包含应用图标的定稿和 [源文件清单](assets/brand/app_icons/provenance/sources.json)，以及同一脸谱的明暗主题、三档尺寸和十二套配色。Android 的自适应图层、启动与通知图标及 Windows 的 ICO 使用同一标识 |
| `assets/illustrations` | 项目原创页面与日历插画，按项目源码许可提供 |
| `assets/pets/_placeholder` | 项目生成的几何占位图，按项目源码许可提供 |
| 商店形象和外部导入文件 | 权利归相应创作者。社区源码与应用不捆绑商店预览图、商店完整形象或内部制作档案。用户安装的形象从本地读取 |

## 随应用分发的字体

所有字体均附 SIL Open Font License 1.1。项目子集经字形裁剪和度量调整，保留原作者署名。字重按应用的字体配置选择。

| 字体 | 来源与版本 | 随包原文 |
| --- | --- | --- |
| Google Sans | [Google Fonts](https://github.com/google/fonts/tree/main/ofl/googlesans) 14.000，四款子集 | [许可](assets/licenses/GoogleSans-OFL.txt) |
| Google Sans Code | [Google Fonts](https://github.com/google/fonts/tree/main/ofl/googlesanscode) 6.001，三款子集 | [许可](assets/licenses/GoogleSansCode-OFL.txt) |
| Noto Sans SC | [Google Fonts](https://github.com/google/fonts/tree/main/ofl/notosanssc) 2.004-H2，可变子集，未以保留名 Source 命名 | [许可](assets/licenses/NotoSansSC-OFL.txt) |
| Source Han Serif CN SemiBold | [Adobe 2.003R](https://github.com/adobe-fonts/source-han-serif/tree/2.003R/SubsetOTF/CN) 的简体中文原件。字体内署名年份为 2017–2024，发行许可署名为 2017–2022，均按上游原件保留 | [许可](assets/licenses/SourceHanSerifCN-OFL.txt) |
| Source Serif 4 Bold | [Adobe 4.005R](https://github.com/adobe-fonts/source-serif/tree/4.005R/TTF) 的静态原件 | [许可](assets/licenses/SourceSerif4-OFL.txt) |

## 代码与原生依赖

- 协议和传输包基于 DSH Go，保留 [上游许可证](docs/DSH_GO_LICENSE)、[第三方声明](docs/DSH_GO_THIRD_PARTY_NOTICES.md) 和 [ds-harness-remote 的 MIT 声明](packages/dsh_remote/LICENSE-ds-harness-remote)。分叉信息见 [dsh_client](packages/dsh_client/VENDORED.md) 与 [dsh_remote](packages/dsh_remote/VENDORED.md)。不随本项目分发的上游网站、吉祥物等也不在本项目授权范围内。
- Android 社区构建从 [固定版本的官方语音包](android/app/libs/SHERPA_ONNX_PROVENANCE.md) 提取校验通过的依赖。保留 [sherpa-onnx 许可](assets/licenses/SherpaOnnx-Apache-2.0.txt)、[JNI 依赖及版本来源](assets/licenses/SherpaOnnx-Dependencies.txt)、[ONNX Runtime 许可](assets/licenses/OnnxRuntime-MIT.txt) 与 [上游第三方声明](assets/licenses/OnnxRuntime-ThirdPartyNotices.txt)。上游第三方声明按原文提供，可能涵盖当前平台未启用的组件。
- 分发含原生库的安装包时，请按实际组件核对许可，随附声明并提供适用的对应源码和构建脚本。尤其核对 eSpeak NG。来源参见 [sherpa-onnx v1.12.14](https://github.com/k2-fsa/sherpa-onnx/tree/v1.12.14) 与 [ONNX Runtime v1.17.1](https://github.com/microsoft/onnxruntime/tree/v1.17.1)。单独提供许可或版本说明不足以履行对应源码的提供义务。
- Flutter 按实际依赖归集许可，项目另行捆绑的声明见 [assets/licenses](assets/licenses)。在手机「设置 → 日志与更新 → 开源许可」中可以离线检索。
