import java.io.File
import java.security.cert.X509Certificate
import java.security.KeyStore
import java.security.MessageDigest
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Never open the other channel's key.properties, including in IDE sync/debug.
// Every production task must select exactly one concrete edition and ABI.
val requested = gradle.startParameter.taskNames.map { it.substringAfterLast(':').lowercase() }
val editions = listOf("community")
val releaseEditions = editions.filter { name ->
    requested.any { it.endsWith("release") && it.contains(name) }
}
val releaseEdition = releaseEditions.singleOrNull()
val projectRoot = rootProject.projectDir.parentFile
val configuredTarget = project.findProperty("target")?.toString() ?: "lib/main.dart"
val selectedTarget = projectRoot.resolve(configuredTarget).canonicalFile
// Local UI samples use separate app data. Only the explicit non-production
// entry point can select this identity, never a production release task.
val previewTarget = "tool/preview/main_android.dart"
val previewBuild = selectedTarget == projectRoot.resolve(previewTarget).canonicalFile
val basePackage = "com.dshpartner.dshpartner"
fun sha256(data: ByteArray): String = MessageDigest.getInstance("SHA-256")
    .digest(data).joinToString("") { "%02x".format(it) }

fun signingPin(edition: String): String =
    System.getenv("DSH_${edition.uppercase()}_CERT_SHA256").orEmpty().lowercase().also {
        check(it.matches(Regex("[a-f0-9]{64}"))) { "Missing signer pin for $edition" }
    }

android {

    namespace = "com.dshpartner.dshpartner"
    buildFeatures { buildConfig = true }
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        // `flutter_local_notifications` 要求 core library desugaring
        // （2026-11-11 引入该插件时开启）。不开会直接卡在
        // `checkX64DebugAarMetadata`：`requires core library desugaring`。
        //
        // 代价是一次 desugar 转换（debug 构建约 +3~5s）。收益是通知栏
        // 进度与「下载完成待安装」通知，那是用户明确要求的。
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    // 按 ABI 分 flavor，与上游 dsh-go 的 `app/android/app/build.gradle.kts` 里 `flavorDimensions` 一段同构。
    // 契约 01 §1.6.1（M0）后两个 flavor 都不再绑任何内核资产目录，flavor 只决定 ndk abiFilters。
    // 开发验证一律用 x64（AVD dshpartner_test 为 x86_64）；交付用户的 release 包用 arm64。
    signingConfigs {
        releaseEdition?.let { edition ->
            val variable = "DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES"
            val propsFile = System.getenv(variable)?.let { file ->
                File(file).also { check(it.isAbsolute) { "Expected absolute signing configuration" } }
            } ?: rootProject.file("community-key.properties")
            check(propsFile.isFile) { "Missing $edition release signing configuration" }
            val props = Properties().apply { propsFile.inputStream().use { load(it) } }
            fun requiredValue(key: String): String = checkNotNull(
                props.getProperty(key)?.takeIf { it.isNotBlank() }
            ) { "Missing $edition signing field $key" }
            val file = propsFile.parentFile.resolve(requiredValue("storeFile")).canonicalFile
            val password = requiredValue("storePassword")
            val alias = requiredValue("keyAlias")
            val pin = signingPin(edition)
            val certificate = KeyStore.getInstance(file, password.toCharArray()).getCertificate(alias)
            check(certificate is X509Certificate &&
                  !certificate.subjectX500Principal.name.contains("CN=Android Debug", true) &&
                  sha256(certificate.encoded) == pin) { "Unexpected $edition release signer" }
            create("${edition}Production") {
                storeFile = file
                storePassword = password
                keyAlias = alias
                keyPassword = requiredValue("keyPassword")
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }
    buildTypes { getByName("release") { signingConfig = null } }
    flavorDimensions += listOf("edition", "abi")
    productFlavors {
        editions.forEach { edition ->
            create(edition) {
                dimension = "edition"
                if (edition == "community") applicationIdSuffix = ".community"
                manifestPlaceholders["appLabel"] = if (edition == "community") "LingPartner 社区版" else "LingPartner"
                if (previewBuild && edition == "community") {
                    applicationIdSuffix = ".preview"
                    manifestPlaceholders["appLabel"] = "LingPartner 体验"
                    signingConfig = signingConfigs.getByName("debug")
                }
                if (edition == releaseEdition) {
                    signingConfig = signingConfigs.getByName("${edition}Production")
                }
            }
        }
        create("x64") {
            dimension = "abi"
            ndk { abiFilters += "x86_64" }
        }
        create("arm64") {
            dimension = "abi"
            ndk { abiFilters += "arm64-v8a" }
        }
    }

    // 契约 01 §1.6.1（M0）：不再有 sourceSets 覆写。
    // 原 x64/arm64 两个 flavor 分别把 ../runtime/x86_64/assets + jniLibs、
    // ../runtime/arm64-v8a 的 jniLibs 绑进包；内核资产退出构建后这两处引用
    // 一并删除，assets 与 jniLibs 回到 Flutter 默认来源（flutter.assets 与
    // android/app/src/main/jniLibs）。§1.7.1 的硬断言因此由「任务图保证」
    // 变成「结构上不存在」。

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = basePackage
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26
        // ===== targetSdk 定案（契约 01 §1.8.4）=====
        // 结论：**保留 28，不在基座包抬升**。判据是契约给的那条硬约束——
        // 「若某 targetSdk 值导致验收 S3（锁屏弹卡）不可达，则该值不采纳」。
        // 28 是当前保活豁免（精确闹钟、FGS 启动限制）的隐式来源；提到 33+ 会
        // 同时收紧 SCHEDULE_EXACT_ALARM（新装默认拒）与 USE_FULL_SCREEN_INTENT，
        // 直接威胁 S3。
        //
        // 这不是「永远不升」：S3 在 06 在场包真机验证通过后，若届时确实需要抬升
        // （例如上架要求），按契约 §1.8.4「先解决权限申报路径再提」。已计入包 01
        // 交付说明的待标定项。
        targetSdk = 28
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }

    // Flutter 的 libflutter.so/libapp.so 与部分插件 native 资产会打进全部 ABI，
    // 单靠 ndk.abiFilters 拦不住（实测 arm64 release 包混入 armeabi-v7a + x86_64 共约 29MB）。
    // 因此按变体显式排除非本变体 ABI；不能放在全局 packaging，否则 x64 开发包也会被剔除。
    androidComponents {
        onVariants(selector().all()) { variant ->
            // productFlavors 是 (dimension, value) 对；dimension 为 "abi"，value 是 x64 / arm64
            val abi = variant.productFlavors.firstOrNull { it.first == "abi" }?.second
            val drop = when (abi) {
                "x64" -> setOf("lib/arm64-v8a/**", "lib/armeabi-v7a/**", "lib/x86/**", "lib/mips/**", "lib/mips64/**")
                "arm64" -> setOf("lib/x86_64/**", "lib/armeabi-v7a/**", "lib/x86/**", "lib/mips/**", "lib/mips64/**")
                else -> emptySet()
            }
            if (drop.isNotEmpty()) variant.packaging.jniLibs.excludes.addAll(drop)
        }
    }

    androidResources {
        noCompress += listOf("gz", "xz", "zst", "tar")
    }

    lint {
        disable += "ExpiredTargetSdkVersion"
    }
}


// 契约 01 §1.6.1（M0）：原先这里把 syncArm64RuntimeAssets 挂到
// merge*Assets 之前，保证 rootfs 过滤副本先产出。该 Sync 任务已随
// runtime/ 一起退出构建，这段 tasks.configureEach 一并删除——
// 现在 mergeAssets 只处理 Flutter 资产与 android/app/src/main/res。

flutter {
    source = "../.."
}

dependencies {
    implementation("org.tukaani:xz:1.10")
    // 轻量对话消息列表（2026-11-22 UI-W1 §4.4 第 2 项）：ScrollView 全量 addView
    // 改为 RecyclerView + ListAdapter/DiffUtil，行按视口回收、只重绑变化的行。
    // 版本锁 1.3.0（本机 gradle 缓存已有，离线可解析）；不随 Flutter 模板浮动。
    implementation("androidx.recyclerview:recyclerview:1.3.0")
    // V1.6-W6：仅引入 Shizuku/Sui 专属授权通道（MIT），严禁无线 ADB 自配对与 Root su。
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")
    // 波次 C 语音朗读：sherpa-onnx 的 Kotlin 类包（本地 jar，Maven Central 无此坐标）。
    // 只有类，不含 .so —— native 库走 src/main/jniLibs/arm64-v8a，由 android{} 里既有的
    // androidComponents 变体排除规则保证只进 arm64 包。x86_64 变体拿不到这两个 .so，
    // engineProbe 会如实报 offline=false，不会出现「装得上但一用就崩」的形态。
    implementation(files("libs/sherpa-onnx-classes.jar"))
    // core library desugaring 的运行时（配合 compileOptions 里的开关）。
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    // reset keep 的白名单是封闭枚举，新增路径漏改枚举会被静默丢弃（契约 10 §10.4.2
    // NB3）。这条纪律只能靠单测守住，因此必须让 Kotlin 单测真的参与 gradle test。
    testImplementation("junit:junit:4.13.2")
}


// Flutter takes one Dart target per Gradle invocation, not per variant. Guard
// the *resolved task graph* as well as the CLI, including cached Flutter tasks.
val module = project
gradle.taskGraph.whenReady {
    val builds = allTasks.filter { it.project == module }.mapNotNull { task ->
        // The Android plugin includes an empty sibling preBuild node to
        // resolve shared JNI metadata. It does not produce or package code.
        // Ignore only this hook; real cross-edition work is still forbidden.
        if (task.name.matches(Regex("pre(Community)(Arm64|X64)(Debug|Profile|Release)Build"))) {
            return@mapNotNull null
        }
        Regex("(Community)(Arm64|X64)(Debug|Profile|Release)", RegexOption.IGNORE_CASE)
            .find(task.name)?.groupValues?.drop(1)?.map { it.lowercase() }
    }.distinct()
    if (builds.isEmpty()) return@whenReady
    check(builds.map { it[0] }.distinct().size == 1) { "Select a single edition" }
    val edition = builds.first()[0]
    if (previewBuild) {
        check(edition == "community" && builds.all { it[2] in setOf("debug", "profile") }) {
            "Local UI samples require a non-release community variant"
        }
    }
    val dartFile = when {
        previewBuild -> previewTarget
        else -> "lib/main.dart"
    }
    check(selectedTarget == projectRoot.resolve(dartFile).canonicalFile) {
        "Wrong Flutter target: $edition requires --target=$dartFile"
    }
    if (builds.any { it[2] == "release" }) {
        check(builds.size == 1 && edition == releaseEdition) { "Select one signed release variant" }
    }

}
