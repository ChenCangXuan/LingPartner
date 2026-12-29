"""社区版独立构建助手。校验构建依赖，默认仅构建、不上传。"""
from __future__ import annotations

import argparse
import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
ISSUE_REPO = re.compile(r"^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$")
SHA256 = re.compile(r"^[0-9a-f]{64}$")


SPEECH_AAR = 'https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.12.14/sherpa-onnx-1.12.14.aar'
SPEECH_SHA256 = '5a629a899888cb2760e245d9d5340858b15591aee7fa13644cf57199ff2829b9'
SPEECH_SIZE = 39_988_286
SPEECH_PARTS = {
    'classes.jar': (
        'android/app/libs/sherpa-onnx-classes.jar',
        '8b5b517c81bf2d686e1361a8b7e323f3e64b9ee2bf33fc94c798b4fe100340a1'),
    'jni/arm64-v8a/libonnxruntime.so': (
        'android/app/src/main/jniLibs/arm64-v8a/libonnxruntime.so',
        'c7c0e6b0f9c364a4df4bfc9a3a3576b691899e96f4d9beb60f3b3a7ce4bf572c'),
    'jni/arm64-v8a/libsherpa-onnx-jni.so': (
        'android/app/src/main/jniLibs/arm64-v8a/libsherpa-onnx-jni.so',
        '637b811e07bd23a3f542618ab73a81437c4fffc9f744ffc2a38f6c13b127ce42'),
}


def prepare_speech(root: Path, archive: Path | None = None) -> None:
    """Install only known AAR entries. Never execute an installer or overwrite local changes."""
    root = root.resolve()
    missing = {}
    for member, (name, expected) in SPEECH_PARTS.items():
        path = root / name
        if path.is_symlink() or path.resolve() != path:
            raise RuntimeError("语音依赖路径存在重定向")
        if not path.exists():
            missing[member] = path
        elif not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected:
            raise RuntimeError(f"已有文件校验失败，未覆盖 {name}")
    if not missing and archive is None:
        return
    if archive is None:
        try:
            with urllib.request.urlopen(SPEECH_AAR, timeout=60) as response:
                data = response.read(SPEECH_SIZE + 1)
        except OSError:
            raise RuntimeError("无法下载离线语音库，可通过 --speech-aar 指定本地官方 AAR") from None
    else:
        with archive.open("rb") as stream:
            data = stream.read(SPEECH_SIZE + 1)
    if len(data) != SPEECH_SIZE or hashlib.sha256(data).hexdigest() != SPEECH_SHA256:
        raise RuntimeError("语音 AAR 与固定发行包不符，已停止构建")
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        parts = {member: z.read(member) for member in SPEECH_PARTS}
    for member, content in parts.items():
        if hashlib.sha256(content).hexdigest() != SPEECH_PARTS[member][1]:
            raise RuntimeError("语音库内部文件校验失败")
    for member, path in missing.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open('xb') as output:
            output.write(parts[member])


def flutter_command() -> str:
    found = shutil.which("flutter")
    if not found:
        raise RuntimeError("系统 PATH 中未找到 flutter")
    return found


def java_home(env: dict[str, str]) -> Path:
    explicit = (env.get("JAVA_HOME") or "").strip()
    if not explicit:
        raise RuntimeError("需要设置 JAVA_HOME 指向 JDK 17")
    home = Path(explicit)
    binary = "javac.exe" if os.name == "nt" else "javac"
    if not (home / "bin" / binary).is_file():
        raise RuntimeError("JAVA_HOME 不是有效的 JDK")
    return home


def check_public_tree(root: Path) -> None:
    if (root / "lib/main_owner.dart").is_file():
        raise RuntimeError("发现内部入口 lib/main_owner.dart，拒绝构建")
    for name in (".env", "android/key.properties"):
        if (root / name).is_file():
            raise RuntimeError(f"发现私有配置 {name}，拒绝构建")


def build_env(env: dict[str, str], *, android_release: bool, root: Path = ROOT) -> dict[str, str]:
    clean = {
        key: value
        for key, value in env.items()
        if not key.upper().startswith(("DSH_OWNER_", "DSHPARTNER_", "DSH_COMMUNITY_"))
        and not key.upper().endswith(("_SECRET", "_API_KEY", "_TOKEN", "_PASSWORD"))
        and key.upper() not in {"DART_DEFINES", "DSH_TTS_BUNDLED_KEY", "LIVE_E2E_MODEL_CONFIG"}
    }
    if not android_release:
        return clean
    props = (env.get("DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES") or "").strip()
    pin = (env.get("DSH_COMMUNITY_CERT_SHA256") or "").strip().lower()
    if not props or not Path(props).is_absolute() or not Path(props).is_file():
        raise RuntimeError("需要 DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES 指向仓外签名配置")
    resolved = Path(props).resolve()
    if resolved.is_relative_to(root.resolve()) or resolved.name == "key.properties":
        raise RuntimeError("社区签名配置必须位于公开源码目录之外")
    if not SHA256.fullmatch(pin):
        raise RuntimeError("需要 64 位小写十六进制的 DSH_COMMUNITY_CERT_SHA256")
    clean["DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES"] = str(resolved)
    clean["DSH_COMMUNITY_CERT_SHA256"] = pin
    return clean


def command_for(
    mode: str,
    *,
    env: dict[str, str],
    issue_repository: str | None = None,
    root: Path = ROOT,
) -> tuple[list[str], dict[str, str]]:
    check_public_tree(root)
    if issue_repository is not None and not ISSUE_REPO.fullmatch(issue_repository):
        raise RuntimeError("--issue-repository 需为 owner/repo 格式")
    defines: list[str] = []
    if issue_repository:
        defines.append(f"--dart-define=LING_ISSUE_REPOSITORY={issue_repository}")
    if mode == "android-debug":
        env = build_env(env, android_release=False)
        cmd = [
            flutter_command(), "build", "apk", "--no-pub", "--debug", "--flavor",
            "communityX64", "--target", "lib/main.dart",
            "--target-platform", "android-x64",
        ]
    elif mode == "android-release":
        env = build_env(env, android_release=True, root=root)
        cmd = [
            flutter_command(), "build", "apk", "--no-pub", "--release",
            "--flavor", "communityArm64", "--target", "lib/main.dart",
            "--target-platform", "android-arm64",
        ]
    elif mode == "windows-release":
        env = build_env(env, android_release=False)
        cmd = [
            flutter_command(), "build", "windows", "--no-pub", "--release",
            "--target", "lib/main_windows.dart",
            "--dart-define=LING_PERSONAL=false",
        ]
    elif mode == "windows-installer":
        env = build_env(env, android_release=False)
        if defines:
            raise RuntimeError("反馈仓库只在编译应用时指定")
        found = re.search(r"(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$", (root / "pubspec.yaml").read_text("utf8"))
        if not found:
            raise RuntimeError("无法读取版本")
        version, build = found.groups()
        cmd = [env.get("INNO_SETUP_ISCC") or "ISCC.exe", "/Qp", "/DEdition=community",
               "/DSourceDir=" + str(root / "build/windows/x64/runner/Release"),
               "/DAppVersion=" + version, "/DAppVersionInfo=" + version + "." + build,
               "/O" + str(root / "dist"), "/FLingPartnerCommunity-" + version + "-" + build,
               str(root / "windows/installer/LingPartner.iss")]
    else:
        raise RuntimeError(f"未知构建模式：{mode}")
    return cmd + defines, env


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "mode",
        choices=("android-debug", "android-release", "windows-release", "windows-installer"),
    )
    parser.add_argument("--speech-aar", type=Path, help="使用本地 sherpa-onnx 1.12.14 官方 AAR")
    parser.add_argument("--issue-repository", help="可选公开仓库 owner/repo")
    parser.add_argument("--dry-run", action="store_true", help="只打印命令，不执行构建")
    args = parser.parse_args(argv)
    try:
        cmd, env = command_for(
            args.mode,
            env=os.environ,
            issue_repository=args.issue_repository,
        )
        if args.mode.startswith("android") and not args.dry_run:
            java_home(env)
            prepare_speech(ROOT, args.speech_aar)
        if args.mode == "windows-installer" and not args.dry_run:
            (ROOT / "dist").mkdir(exist_ok=True)
        print(" ".join(cmd))
        if args.dry_run:
            return 0
        return subprocess.call(cmd, cwd=ROOT, env=env, timeout=1800,
                               creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        print(f"社区构建已停止：{error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
