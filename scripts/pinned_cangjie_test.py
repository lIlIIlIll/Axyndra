#!/usr/bin/env python3
"""Regression tests for toolchain-isolated canonical Cangjie targets."""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "scripts" / "pinned_cangjie"


class PinnedCangjieTest(unittest.TestCase):
    def make_sdk(self, root: Path, version: str, invocation_log: Path) -> Path:
        sdk = root / version
        (sdk / "bin").mkdir(parents=True)
        (sdk / "tools" / "bin").mkdir(parents=True)
        stdx = sdk / "linux_x86_64_cjnative" / "dynamic" / "stdx"
        stdx.mkdir(parents=True)
        (stdx / "libstdx.crypto.digest.so").touch()
        cjc = sdk / "bin" / "cjc"
        cjc.write_text(f"#!/bin/sh\necho 'Cangjie Compiler: {version}'\n", encoding="utf-8")
        cjpm = sdk / "tools" / "bin" / "cjpm"
        cjpm.write_text(
            "#!/bin/sh\n"
            "if [ \"${1:-}\" = --version ]; then\n"
            f"  echo 'Cangjie Project Manager: {version}'\n"
            "else\n"
            f"  printf '%s\\n' \"$*\" >> '{invocation_log}'\n"
            "fi\n",
            encoding="utf-8",
        )
        cjc.chmod(0o755)
        cjpm.chmod(0o755)
        return sdk

    def run_wrapper(self, sdk: Path, root: Path, log: Path, compiler: Path | None = None, command=("cjpm", "build")) -> str:
        selected_compiler = str(compiler) if compiler is not None else shutil.which("clang")
        if selected_compiler is None:
            self.skipTest("clang is unavailable")
        fake_oros_linux = root / "fake-oros-linux"
        fake_oros_tls = root / "fake-oros-tls" / "lib"
        fake_oros_linux.mkdir(parents=True, exist_ok=True)
        fake_oros_tls.mkdir(parents=True, exist_ok=True)
        (fake_oros_linux / "liboros_linux_native.a").write_bytes(b"stub")
        (fake_oros_tls / "liboros_tls_awslc.a").write_bytes(b"stub")
        environment = {
            **{key: value for key, value in os.environ.items() if key not in (
                "AXYNDRA_REQUIRE_EXACT_TOOLCHAIN", "AXYNDRA_MIN_CJC_VERSION", "AXYNDRA_MIN_CJPM_VERSION",
                "AXYNDRA_CI_EXPECTED_CJC_VERSION", "AXYNDRA_CI_EXPECTED_CJPM_VERSION")},
            "AXYNDRA_SDK_ROOT": str(sdk),
            "AXYNDRA_SDK_CHECK_CACHE_DIR": str(root / "sdk-cache"),
            "AXYNDRA_NATIVE_CC": selected_compiler,
            "AXYNDRA_NATIVE_OUTPUT": str(root / "libprocess4cj_native.so"),
            "AXYNDRA_NETWORK_BRIDGE_OUTPUT": str(root / "sandbox-net-bridge"),
            "AXYNDRA_CANONICAL_TARGET_ROOT": str(root / "targets"),
            "OROS_NATIVE_DIR": str(fake_oros_linux),
            "OROS_TLS_NATIVE_DIR": str(fake_oros_tls),
        }
        result = subprocess.run(
            [str(WRAPPER), *command],
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        if command == ("--print-cjpm-target",):
            return result.stdout.strip()
        return log.read_text(encoding="utf-8").splitlines()[-1]

    def test_print_target_matches_build_without_invoking_cjpm_build(self) -> None:
        import shlex
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "invocations.log"
            sdk = self.make_sdk(root, "1.3.0-alpha.20261230001009", log)
            invocation = shlex.split(self.run_wrapper(sdk, root, log))
            expected = invocation[invocation.index("--target-dir") + 1]
            before = log.read_text()
            actual = self.run_wrapper(sdk, root, log, command=("--print-cjpm-target",))
            self.assertTrue(Path(actual).is_absolute())
            self.assertEqual(actual, expected)
            self.assertEqual(log.read_text(), before)

    def test_canonical_target_changes_with_sdk_identity(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "invocations.log"
            first_sdk = self.make_sdk(root, "1.3.0-alpha.20261230001009", log)
            second_sdk = self.make_sdk(root, "1.3.0", log)

            first = self.run_wrapper(first_sdk, root, log)
            repeated = self.run_wrapper(first_sdk, root, log)
            second = self.run_wrapper(second_sdk, root, log)

            self.assertEqual(first, repeated)
            self.assertNotEqual(first, second)
            self.assertIn("--target-dir", first)
            self.assertIn("--target-dir", second)

    def test_canonical_target_changes_after_in_place_compiler_upgrade(self) -> None:
        real_clang = shutil.which("clang")
        if real_clang is None:
            self.skipTest("clang is unavailable")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "invocations.log"
            sdk = self.make_sdk(root, "1.3.0-alpha.20261230001009", log)
            compiler = root / "clang"

            def write_compiler(version: int) -> None:
                compiler.write_text(
                    "#!/bin/sh\n"
                    "if [ \"${1:-}\" = --version ]; then\n"
                    f"  echo 'clang version {version}.0.0'\n"
                    "  exit 0\n"
                    "fi\n"
                    f"exec '{real_clang}' \"$@\"\n",
                    encoding="utf-8",
                )
                compiler.chmod(0o755)

            write_compiler(17)
            first = self.run_wrapper(sdk, root, log, compiler)
            write_compiler(18)
            second = self.run_wrapper(sdk, root, log, compiler)
            self.assertNotEqual(first, second)


if __name__ == "__main__":
    unittest.main()
