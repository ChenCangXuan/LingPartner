pluginManagement {
    repositories {
        maven("https://maven-central.storage-download.googleapis.com/maven2")
        google()
        mavenCentral()
        gradlePluginPortal()
    }
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        maven("https://maven-central.storage-download.googleapis.com/maven2")
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

// 仓库模式与 settings 级仓库清单在这里显式声明，不依赖机器上的全局 init 脚本。
// 原因：共享的 gradle init 脚本会把仓库模式设为 PREFER_SETTINGS 并在 settings 级
// 补镜像，于是各插件 build.gradle 里声明的项目级仓库会被忽略；而 flutter_webrtc
// 依赖 com.github.davidliu:audioswitch（jitpack 坐标），只写在它自己的项目级仓库里。
// settings 级不带 jitpack 时，解析期直接报 Could not find，整包构建与界面走查全卡死。
// 实测依据：报错搜索清单里出现 aliyun 三个镜像与 mavenCentral，唯独没有 jitpack。
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.PREFER_SETTINGS)
    repositories {
        maven("https://maven-central.storage-download.googleapis.com/maven2")
        google()
        mavenCentral()
        maven("https://jitpack.io")
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "8.11.1" apply false
    id("org.jetbrains.kotlin.android") version "2.2.20" apply false
}

include(":app")
