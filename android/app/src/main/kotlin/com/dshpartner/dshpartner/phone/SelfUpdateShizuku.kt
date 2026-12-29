package com.dshpartner.dshpartner.phone

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build
import java.io.File
import java.security.MessageDigest

/**
 * 纯 JVM 可测的同签名 + 严格递增 versionCode 自更新校验器（V1.6-W6）。
 */
enum class SelfUpdateRejectCode {
    PACKAGE_MISMATCH,
    SIGNATURE_MISMATCH,
    VERSION_DOWNGRADE,
    APK_INVALID,
}

sealed class SelfUpdateVerification {
    data class Verified(
        val certDigestSha256: String,
        val fromVersionCode: Long,
        val toVersionCode: Long,
    ) : SelfUpdateVerification()

    data class Rejected(
        val code: SelfUpdateRejectCode,
        val reason: String,
    ) : SelfUpdateVerification()
}

object SelfUpdateVerifier {

    fun verify(
        expectedPackage: String,
        apkPackage: String?,
        installedCertDigests: Set<String>,
        apkCertDigests: Set<String>,
        installedVersionCode: Long,
        apkVersionCode: Long,
    ): SelfUpdateVerification {
        if (apkPackage.isNullOrBlank() || apkCertDigests.isEmpty() || installedCertDigests.isEmpty()) {
            return SelfUpdateVerification.Rejected(
                SelfUpdateRejectCode.APK_INVALID,
                "安装包信息不完整或无法读取签名证书",
            )
        }
        if (apkPackage != expectedPackage) {
            return SelfUpdateVerification.Rejected(
                SelfUpdateRejectCode.PACKAGE_MISMATCH,
                "安装包应用标识与当前应用不一致",
            )
        }
        if (installedCertDigests != apkCertDigests) {
            return SelfUpdateVerification.Rejected(
                SelfUpdateRejectCode.SIGNATURE_MISMATCH,
                "安装包签名证书与当前已安装版本不一致，已拒绝安装",
            )
        }
        if (apkVersionCode <= installedVersionCode) {
            return SelfUpdateVerification.Rejected(
                SelfUpdateRejectCode.VERSION_DOWNGRADE,
                "安装包版本号未高于当前版本（$apkVersionCode <= $installedVersionCode），已拒绝降级安装",
            )
        }
        return SelfUpdateVerification.Verified(
            certDigestSha256 = apkCertDigests.sorted().first(),
            fromVersionCode = installedVersionCode,
            toVersionCode = apkVersionCode,
        )
    }

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }
}

sealed class SelfUpdateInstallResult {
    object InstalledSilently : SelfUpdateInstallResult()
    object FallbackToSystemInstaller : SelfUpdateInstallResult()
    data class Rejected(val code: SelfUpdateRejectCode, val reason: String) : SelfUpdateInstallResult()
}

/**
 * 同签名校验 + Shizuku 静默自更新通道（V1.6-W6）。
 */
object SelfUpdateShizuku {

    fun verifyApk(context: Context, apkFile: File): SelfUpdateVerification {
        val pm = context.packageManager
        val installedInfo = readInstalledPackageInfo(pm, context.packageName)
            ?: return SelfUpdateVerification.Rejected(
                SelfUpdateRejectCode.APK_INVALID,
                "无法读取当前应用签名信息",
            )
        val archiveInfo = readArchivePackageInfo(pm, apkFile.absolutePath)
            ?: return SelfUpdateVerification.Rejected(
                SelfUpdateRejectCode.APK_INVALID,
                "无法解析安装包签名信息",
            )

        return SelfUpdateVerifier.verify(
            expectedPackage = context.packageName,
            apkPackage = archiveInfo.packageName,
            installedCertDigests = extractCertDigests(installedInfo),
            apkCertDigests = extractCertDigests(archiveInfo),
            installedVersionCode = extractVersionCode(installedInfo),
            apkVersionCode = extractVersionCode(archiveInfo),
        )
    }

    /**
     * 先执行同签名与严格递增 versionCode 校验：
     * - 校验不通过：强制拒绝（严防跨签名劫持或降级安装）；
     * - 校验通过且 Shizuku 已授权：走 Shizuku 静默安装；
     * - 校验通过但 Shizuku 未授权：回落系统安装器常规确认。
     */
    fun trySilentInstall(context: Context, apkFile: File): SelfUpdateInstallResult {
        when (val verdict = verifyApk(context, apkFile)) {
            is SelfUpdateVerification.Rejected ->
                return SelfUpdateInstallResult.Rejected(verdict.code, verdict.reason)
            is SelfUpdateVerification.Verified -> {
                if (!ShizukuBridge.hasPermission()) {
                    return SelfUpdateInstallResult.FallbackToSystemInstaller
                }
                val (ok, _) = runCatching {
                    PrivilegedDisplayClient.installApk(context, apkFile.absolutePath)
                }.getOrDefault(false to "ERROR")
                return if (ok) {
                    SelfUpdateInstallResult.InstalledSilently
                } else {
                    SelfUpdateInstallResult.FallbackToSystemInstaller
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun readInstalledPackageInfo(pm: PackageManager, pkg: String): PackageInfo? = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pm.getPackageInfo(pkg, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            pm.getPackageInfo(pkg, PackageManager.GET_SIGNATURES)
        }
    }.getOrNull()

    @Suppress("DEPRECATION")
    private fun readArchivePackageInfo(pm: PackageManager, path: String): PackageInfo? = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNATURES)
        }
    }.getOrNull()

    @Suppress("DEPRECATION")
    private fun extractCertDigests(info: PackageInfo): Set<String> {
        val signatures: Array<Signature> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = info.signingInfo ?: return emptySet()
            if (signingInfo.hasMultipleSigners()) {
                signingInfo.apkContentsSigners
            } else {
                signingInfo.signingCertificateHistory
            } ?: emptyArray()
        } else {
            info.signatures ?: emptyArray()
        }
        return signatures.map { SelfUpdateVerifier.sha256Hex(it.toByteArray()) }.toSet()
    }

    @Suppress("DEPRECATION")
    private fun extractVersionCode(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
}
