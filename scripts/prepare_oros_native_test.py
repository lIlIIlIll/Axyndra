#!/usr/bin/env python3
"""Regression tests for scripts/prepare_oros_native.sh."""

from __future__ import annotations

import hashlib
import os
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "prepare_oros_native.sh"


def parse_env(stdout: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in stdout.strip().splitlines():
        key, value = line.split("=", 1)
        values[key] = value
    return values


class PrepareOrosNativeTest(unittest.TestCase):
    def make_fake_repo(self, base: Path) -> tuple[Path, Path, str]:
        repo = base / "repo"
        (repo / "scripts").mkdir(parents=True)
        (repo / "vendor/oros/src/platforms/linux/native").mkdir(parents=True)
        (repo / "vendor/oros/src/providers/tls/native").mkdir(parents=True)
        (repo / "vendor/oros/tests/consumer/native").mkdir(parents=True)

        script_copy = repo / "scripts/prepare_oros_native.sh"
        script_copy.write_bytes(SCRIPT.read_bytes())
        script_copy.chmod(0o755)

        (repo / "vendor/oros/LICENSE").write_text("oros-license\n", encoding="utf-8")
        (repo / "vendor/oros/THIRD_PARTY_NOTICES.md").write_text("notices\n", encoding="utf-8")
        (repo / "vendor/oros/src/platforms/linux/native/ol_native.c").write_text("int x;\n", encoding="utf-8")
        (repo / "vendor/oros/tests/consumer/native/tls_provider_abi.c").write_text("int main(void){return 0;}\n", encoding="utf-8")

        aws_src = base / "aws-src"
        aws_src.mkdir()
        (aws_src / "marker.txt").write_text("ok\n", encoding="utf-8")

        verify_script = ROOT / "vendor/oros/src/providers/tls/native/verify_tree.py"
        # Import git_tree from real verify_tree.py to compute the exact synthetic tree hash.
        import importlib.util
        spec = importlib.util.spec_from_file_location("verify_tree", verify_script)
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        expected_tree = mod.git_tree(aws_src.resolve(), aws_src.resolve()).hex()

        fake_verify = repo / "vendor/oros/src/providers/tls/native/verify_tree.py"
        fake_verify.write_text(
            verify_script.read_text(encoding="utf-8").replace(mod.TREE, expected_tree),
            encoding="utf-8",
        )
        fake_verify.chmod(0o755)

        # Patch AWS_LC_TREE in the copied wrapper to match the synthetic fixture.
        script_copy.write_text(
            script_copy.read_text(encoding="utf-8").replace(
                'readonly AWS_LC_TREE="ae54cd9455f9630451d505855afe808a9f028b25"',
                f'readonly AWS_LC_TREE="{expected_tree}"',
            ),
            encoding="utf-8",
        )

        linux_build = repo / "vendor/oros/src/platforms/linux/build_native.sh"
        linux_build.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'mkdir -m 700 -- "$1"\n'
            'echo linux-build >> "${BUILD_LOG:?}"\n'
            'printf "linux-archive\\n" > "$1/liboros_linux_native.a"\n'
            'printf "oros-license\\n" > "$1/LICENSE"\n',
            encoding="utf-8",
        )
        linux_build.chmod(0o755)

        tls_build = repo / "vendor/oros/src/providers/tls/build_native.sh"
        tls_build.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'if [[ -v LD_PRELOAD || -v LD_AUDIT || -v LD_LIBRARY_PATH ]]; then\n'
            '  echo "dirty loader env" >&2; exit 2\n'
            "fi\n"
            'mkdir -m 700 -p -- "$2/lib" "$2/licenses/aws-lc"\n'
            'echo tls-build >> "${BUILD_LOG:?}"\n'
            'printf "tls-archive\\n" > "$2/lib/liboros_tls_awslc.a"\n'
            'printf "lic\\n" > "$2/licenses/aws-lc/LICENSE"\n'
            'printf "not\\n" > "$2/licenses/aws-lc/NOTICE"\n'
            '(cd "$2" && sha256sum lib/liboros_tls_awslc.a licenses/aws-lc/LICENSE licenses/aws-lc/NOTICE > SHA256SUMS)\n',
            encoding="utf-8",
        )
        tls_build.chmod(0o755)
        return repo, aws_src, expected_tree

    def run_prepare(self, repo: Path, cache: Path, extra_env: dict[str, str], *args: str) -> subprocess.CompletedProcess[str]:
        env = {
            **os.environ,
            "AXYNDRA_OROS_CACHE_DIR": str(cache),
            **extra_env,
        }
        return subprocess.run(
            [str(repo / "scripts/prepare_oros_native.sh"), *args],
            env=env,
            text=True,
            capture_output=True,
        )

    def test_offline_pre_staged_source_builds_once_and_reuses_cache(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo, aws_src, _ = self.make_fake_repo(base)
            cache = base / "cache"
            build_log = base / "builds.log"
            extra = {
                "OROS_AWS_LC_SOURCE_DIR": str(aws_src),
                "BUILD_LOG": str(build_log),
                "LD_LIBRARY_PATH": "/should/be/unset/for/tls",
            }
            first = self.run_prepare(repo, cache, extra)
            self.assertEqual(first.returncode, 0, first.stderr)
            env1 = parse_env(first.stdout)
            self.assertTrue((Path(env1["OROS_NATIVE_DIR"]) / "liboros_linux_native.a").is_file())
            self.assertTrue((Path(env1["OROS_TLS_NATIVE_DIR"]) / "liboros_tls_awslc.a").is_file())
            self.assertEqual(build_log.read_text(encoding="utf-8").splitlines(), ["linux-build", "tls-build"])

            second = self.run_prepare(repo, cache, extra)
            self.assertEqual(second.returncode, 0, second.stderr)
            self.assertEqual(parse_env(second.stdout), env1)
            self.assertEqual(build_log.read_text(encoding="utf-8").splitlines(), ["linux-build", "tls-build"])

    def test_rejects_cache_inside_repository_and_bad_tree_and_offline_miss(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo, aws_src, _ = self.make_fake_repo(base)
            build_log = base / "builds.log"

            inside = self.run_prepare(repo, repo / ".cache", {"BUILD_LOG": str(build_log)})
            self.assertNotEqual(inside.returncode, 0)
            self.assertIn("outside repository", inside.stderr)

            (aws_src / "tampered.txt").write_text("bad\n", encoding="utf-8")
            bad_tree = self.run_prepare(
                repo,
                base / "cache-bad",
                {"OROS_AWS_LC_SOURCE_DIR": str(aws_src), "BUILD_LOG": str(build_log)},
            )
            self.assertNotEqual(bad_tree.returncode, 0)
            self.assertIn("refusing AWS-LC tree", bad_tree.stderr)

            offline = self.run_prepare(
                repo,
                base / "cache-offline",
                {"OROS_AWS_LC_OFFLINE": "1", "BUILD_LOG": str(build_log)},
            )
            self.assertNotEqual(offline.returncode, 0)
            self.assertIn("offline mode enabled", offline.stderr)

    def test_offline_archive_and_concurrent_runs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo, aws_src, _ = self.make_fake_repo(base)
            cache = base / "cache"
            build_log = base / "builds.log"
            archive = base / "aws-lc.tar.gz"
            with tarfile.open(archive, "w:gz") as tf:
                tf.add(aws_src, arcname="aws-lc-pinned")
            env = {
                **os.environ,
                "AXYNDRA_OROS_CACHE_DIR": str(cache),
                "OROS_AWS_LC_ARCHIVE": str(archive),
                "OROS_AWS_LC_OFFLINE": "1",
                "BUILD_LOG": str(build_log),
            }
            p1 = subprocess.Popen([str(repo / "scripts/prepare_oros_native.sh")], env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            p2 = subprocess.Popen([str(repo / "scripts/prepare_oros_native.sh")], env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            out1, err1 = p1.communicate(timeout=30)
            out2, err2 = p2.communicate(timeout=30)
            self.assertEqual(p1.returncode, 0, err1)
            self.assertEqual(p2.returncode, 0, err2)
            self.assertEqual(parse_env(out1), parse_env(out2))
            self.assertEqual(sorted(build_log.read_text(encoding="utf-8").splitlines()), ["linux-build", "tls-build"])


if __name__ == "__main__":
    unittest.main()
