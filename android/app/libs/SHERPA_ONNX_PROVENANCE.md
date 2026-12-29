# sherpa-onnx 原生产物来源与许可

本目录的 `sherpa-onnx-classes.jar` 与 `android/app/src/main/jniLibs/arm64-v8a/` 下的两个 `.so` 都不是本地编译产物，而是从上游官方 AAR 里原样取出的字节。本文件记录取件坐标、校验值与许可，供后续升级与审计对照。

## 一、上游坐标

| 项 | 内容 |
|---|---|
| 项目 | sherpa-onnx，https://github.com/k2-fsa/sherpa-onnx |
| 版本 | 1.12.14 |
| 原始 AAR SHA-256 | `5a629a899888cb2760e245d9d5340858b15591aee7fa13644cf57199ff2829b9` |
| 原始产物 | `sherpa-onnx-1.12.14.aar`（39,988,286 字节） |
| 下载地址 | `https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.12.14/sherpa-onnx-1.12.14.aar` |
| 内置的 ONNX 运行时 | onnxruntime 1.17.1（由上游随 AAR 一并分发） |
| 许可 | sherpa-onnx：Apache-2.0；onnxruntime：MIT |

## 二、入库的三个文件

这些路径由社区构建脚本从通过校验的官方 AAR 生成。公开仓库只提供取件坐标、校验值和声明。

| 本仓库路径 | 取自 AAR 内路径 | 字节 | SHA-256 |
|---|---|---|---|
| `android/app/libs/sherpa-onnx-classes.jar` | `classes.jar` | 191,011 | `8b5b517c81bf2d686e1361a8b7e323f3e64b9ee2bf33fc94c798b4fe100340a1` |
| `android/app/src/main/jniLibs/arm64-v8a/libonnxruntime.so` | `jni/arm64-v8a/libonnxruntime.so` | 15,988,232 | `c7c0e6b0f9c364a4df4bfc9a3a3576b691899e96f4d9beb60f3b3a7ce4bf572c` |
| `android/app/src/main/jniLibs/arm64-v8a/libsherpa-onnx-jni.so` | `jni/arm64-v8a/libsherpa-onnx-jni.so` | 4,879,832 | `637b811e07bd23a3f542618ab73a81437c4fffc9f744ffc2a38f6c13b127ce42` |

三个文件的哈希与 AAR 内同名文件逐字节相同，未经改动、未重打包、未裁剪。

## 三、只取 arm64-v8a 的原因

AAR 内另有 `armeabi-v7a`、`x86`、`x86_64` 三套 `.so`（合计约 84 MB），本仓一律不取：

- 社区版交付包使用 `arm64-v8a`（`--flavor communityArm64`），开发验证包使用 `x86_64`（`--flavor communityX64`）。首次编译请使用 `scripts/community_build.py` 准备依赖。
- 离线语音包的推理能力只在 arm64 上提供，x86_64 开发现场走云端流式与系统语音兜底，因此不需要 x86_64 的推理库；这也让开发包不额外背上约 25 MB 的原生库。
- `android/app/build.gradle.kts` 的 `androidComponents` 变体排除规则会再兜一层：`x64` 变体丢弃 `lib/arm64-v8a/**`，`arm64` 变体丢弃 `lib/x86_64/**` 等非目标架构，确保两个 flavor 都不会混入对方的 `.so`。

## 四、升级步骤

1. 从上游下载新版本 AAR，先核对来源和完整摘要，在临时目录提取上表中的三个文件。
2. 用 `Get-FileHash -Algorithm SHA256` 重新计算三个文件的哈希，更新本文件第一、二节，并同步核查依赖许可和对应源码。
3. 若上游新增了 Kotlin API（类名或方法签名变化），同步检查 `android/app/src/main/kotlin/com/dshpartner/dshpartner/tts/` 下的调用点。
4. 同步 `scripts/community_build.py` 的版本与校验值并实际构建，确认两个 flavor 的 APK 里仍只含目标架构的 `.so`。

## 五、许可全文

- Apache-2.0：https://www.apache.org/licenses/LICENSE-2.0
- MIT：https://opensource.org/licenses/MIT

随应用和源码分发的原文在 `assets/licenses/`。`SherpaOnnx-Apache-2.0.txt` 取自 k2-fsa/sherpa-onnx v1.12.14 的 LICENSE，`OnnxRuntime-MIT.txt` 与 `OnnxRuntime-ThirdPartyNotices.txt` 取自 microsoft/onnxruntime v1.17.1 的 LICENSE 和 ThirdPartyNotices.txt。JNI 依赖声明见 `SherpaOnnx-Dependencies.txt`。升级时同步核对原始 AAR、三个解包文件与相应许可。
