#!/usr/bin/env python3
"""Unit tests for AWS-LC license bundling in scripts/package_host_licenses.py."""

from __future__ import annotations

import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import package_host_licenses  # noqa: E402


class PackageHostLicensesTest(unittest.TestCase):
    def make_layout(self, base: Path) -> tuple[Path, Path, Path, Path]:
        pkg_root = base / "pkg"
        (pkg_root / "bin").mkdir(parents=True)
        (pkg_root / "bin/axyndra").write_bytes(b"binary")

        sdk = base / "sdk"
        sdk.mkdir()
        (sdk / "LICENSE").write_text("sdk\n", encoding="utf-8")

        stdx_base = base / "stdx-pkg"
        stdx_root = stdx_base / "dynamic/stdx"
        stdx_root.mkdir(parents=True)
        (stdx_base / "LICENSE").write_text("stdx\n", encoding="utf-8")
        (stdx_base / "Open_Source_Software_Notice.docx").write_bytes(b"docx")

        repo = base / "repo"
        (repo / "vendor/oros/third_party/yjson").mkdir(parents=True)
        (repo / "vendor/llm4cj").mkdir(parents=True)
        (repo / "LICENSE").write_text("axyndra\n", encoding="utf-8")
        (repo / "vendor/oros/LICENSE").write_text("oros\n", encoding="utf-8")
        (repo / "vendor/oros/THIRD_PARTY_NOTICES.md").write_text("notices\n", encoding="utf-8")
        (repo / "vendor/oros/third_party/yjson/LICENSE").write_text("yjson\n", encoding="utf-8")
        for name in ("public_suffix/LICENSE.MPL-2.0", "rfc7541/LICENSE"):
            license_file = repo / "vendor/oros/third_party" / name
            license_file.parent.mkdir()
            license_file.write_text("license\n", encoding="utf-8")
        (repo / "vendor/llm4cj/LICENSE").write_text("llm4cj\n", encoding="utf-8")
        return pkg_root, sdk, stdx_root, repo / "LICENSE"

    def test_copies_aws_lc_licenses_when_tls_package_provided(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            pkg_root, sdk, stdx_root, repo_license = self.make_layout(base)
            tls_pkg = base / "tls-pkg"
            aws_dir = tls_pkg / "licenses/aws-lc"
            aws_dir.mkdir(parents=True)

            # Use the real cached AWS-LC license files if available; otherwise verify mismatch fails.
            real_aws_dir = Path.home() / ".cache/axyndra/oros-native/tls"
            candidates = list(real_aws_dir.glob("*/licenses/aws-lc/LICENSE"))
            if candidates:
                src_dir = candidates[0].parent
                result = package_host_licenses.publish(pkg_root, sdk, stdx_root, repo_license, src_dir.parent.parent)
                self.assertIn("oros/aws-lc/LICENSE", result["license_files"])
                self.assertIn("oros/aws-lc/NOTICE", result["license_files"])
                self.assertTrue((pkg_root / "licenses/oros/aws-lc/LICENSE").is_file())
                self.assertTrue((pkg_root / "licenses/oros/aws-lc/NOTICE").is_file())
                prov = json.loads((pkg_root / "license-provenance.json").read_text(encoding="utf-8"))
                self.assertEqual(
                    prov["license_files"]["oros/aws-lc/LICENSE"],
                    package_host_licenses.PINNED_AWS_LC_LICENSES["oros/aws-lc/LICENSE"],
                )
            else:
                (aws_dir / "LICENSE").write_text("wrong\n", encoding="utf-8")
                (aws_dir / "NOTICE").write_text("wrong\n", encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "digest mismatch"):
                    package_host_licenses.publish(pkg_root, sdk, stdx_root, repo_license, tls_pkg)

    def test_rejects_tampered_aws_lc_license(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            pkg_root, sdk, stdx_root, repo_license = self.make_layout(base)
            tls_pkg = base / "tls-pkg"
            aws_dir = tls_pkg / "licenses/aws-lc"
            aws_dir.mkdir(parents=True)
            (aws_dir / "LICENSE").write_text("tampered\n", encoding="utf-8")
            (aws_dir / "NOTICE").write_text("tampered\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                package_host_licenses.publish(pkg_root, sdk, stdx_root, repo_license, tls_pkg)


if __name__ == "__main__":
    unittest.main()
