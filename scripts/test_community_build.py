import hashlib
import io
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import community_build  # noqa: E402


class CommunityBuildTests(unittest.TestCase):
    def setUp(self):
        if not shutil.which("flutter"):
            flutter = mock.patch.object(community_build, "flutter_command", return_value="flutter")
            flutter.start()
            self.addCleanup(flutter.stop)
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "repo"
        self.root.mkdir()
        (self.root / "pubspec.yaml").write_text("version: 1.2.3+4\n")
        self.env = {
            "PATH": os.environ.get("PATH", ""),
            "JAVA_HOME": str(self.root / "jdk"),
        }
        (self.root / "jdk/bin").mkdir(parents=True)
        (self.root / "jdk/bin/javac.exe").touch()
        shutil.copy2(ROOT / "scripts/community_build.py", self.root / "build.py")
        self.env["DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES"] = str(
            self.root.parent / "community-key.properties"
        )
        Path(self.env["DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES"]).touch()
        self.env["DSH_COMMUNITY_CERT_SHA256"] = "a" * 64

    def call(self, mode, **kwargs):
        return community_build.command_for(
            mode, env=self.env, root=self.root, **kwargs
        )[0]

    def test_speech_archive_is_pinned_and_reused_without_overwriting(self):
        archive = self.root.parent / "sdk.aar"
        payload = b"verified fixture"
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("classes.jar", payload)
            z.writestr("../escape", b"ignored")
        out = self.root / "android/app/libs/helper.jar"
        data = archive.read_bytes()
        parts = {"classes.jar": ("android/app/libs/helper.jar", hashlib.sha256(payload).hexdigest())}
        with mock.patch.multiple(community_build, SPEECH_SHA256=hashlib.sha256(data).hexdigest(),
                                 SPEECH_SIZE=len(data), SPEECH_PARTS=parts), \
                mock.patch.object(community_build.urllib.request, "urlopen") as request:
            archive.write_bytes(b"!" + data[1:])
            with self.assertRaises(RuntimeError):
                community_build.prepare_speech(self.root, archive)
            self.assertFalse(out.exists())
            archive.write_bytes(data)
            with mock.patch.object(community_build, "SPEECH_PARTS", {"classes.jar":(parts["classes.jar"][0], "0"*64)}):
                with self.assertRaises(RuntimeError):
                    community_build.prepare_speech(self.root, archive)
            self.assertFalse(out.exists())
            community_build.prepare_speech(self.root, archive)
            self.assertEqual(out.read_bytes(), payload)
            self.assertFalse((self.root.parent/"escape").exists())
            community_build.prepare_speech(self.root)
            request.assert_not_called()
            out.write_bytes(b"local change")
            with self.assertRaises(RuntimeError):
                community_build.prepare_speech(self.root)
            self.assertEqual(out.read_bytes(), b"local change")
            out.unlink()
            request.return_value = io.BytesIO(data)
            community_build.prepare_speech(self.root)
            self.assertEqual(out.read_bytes(), payload)
            request.assert_called_once_with(community_build.SPEECH_AAR, timeout=60)

    def test_android_debug_and_release(self):
        cmd = self.call("android-debug")
        self.assertIn("--debug", cmd)
        self.assertIn("--flavor", cmd)
        self.assertEqual(cmd[cmd.index("--flavor") + 1], "communityX64")
        self.assertEqual(cmd[cmd.index("--target") + 1], "lib/main.dart")
        self.assertNotIn("--dart-define=LING_PERSONAL=true", cmd)
        cmd = self.call("android-release", issue_repository="owner/repo")
        self.assertEqual(cmd[cmd.index("--flavor") + 1], "communityArm64")
        self.assertIn("--release", cmd)
        self.assertIn("--dart-define=LING_ISSUE_REPOSITORY=owner/repo", cmd)

    def test_windows_release_and_installer(self):
        cmd = self.call("windows-release")
        self.assertEqual(cmd[cmd.index("--target") + 1], "lib/main_windows.dart")
        self.assertIn("--dart-define=LING_PERSONAL=false", cmd)
        cmd = self.call("windows-installer")
        self.assertTrue(cmd[-1].endswith("LingPartner.iss"))
        self.assertIn("/DEdition=community", cmd)
        self.assertIn("/DAppVersionInfo=1.2.3.4",cmd)

    def test_reject_private_sources_and_defines(self):
        (self.root / "lib").mkdir()
        (self.root / "lib/main_owner.dart").touch()
        for mode in ("android-debug", "android-release", "windows-release", "windows-installer"):
            with self.assertRaises(RuntimeError):
                self.call(mode)
        (self.root / "lib/main_owner.dart").unlink()
        with self.assertRaises(RuntimeError):
            self.call("android-debug", issue_repository="owner/../repo")
        self.env["DSH_OWNER_CERT_SHA256"] = "b" * 64
        _, env = community_build.command_for("android-release", env=self.env, root=self.root)
        self.assertNotIn("DSH_OWNER_CERT_SHA256", env)

    def test_android_release_requires_independent_signing(self):
        for key, value in (
            ("DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES", ""),
            ("DSH_COMMUNITY_CERT_SHA256", "bad"),
        ):
            saved = self.env[key]
            self.env[key] = value
            with self.assertRaises(RuntimeError):
                self.call("android-release")
            self.env[key] = saved
        inside = self.root / "key.properties"
        inside.touch()
        self.env["DSHPARTNER_COMMUNITY_SIGNING_PROPERTIES"] = str(inside)
        with self.assertRaises(RuntimeError):
            self.call("android-release")


if __name__ == "__main__":
    unittest.main()
