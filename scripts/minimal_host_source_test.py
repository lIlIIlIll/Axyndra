import hashlib
import json
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from minimal_host_source import materialize, package_closure, SourceBoundaryError


class MinimalHostSourceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / "repo"
        self.root.mkdir()
        self.package("agent_minimal", 'core = { path = "../core" }')
        self.package("core")

    def package(self, name, dependencies="", package_name=None):
        p = self.root / name
        p.mkdir(parents=True, exist_ok=True)
        (p / "src").mkdir(exist_ok=True)
        (p / "src/main.cj").write_text("package " + name.replace("/", "_") + "\n", encoding="utf-8")
        declared_name = package_name or name.rsplit("/", 1)[-1]
        (p / "cjpm.toml").write_text('[package]\nname = "' + declared_name + '"\n[dependencies]\n' + dependencies + '\n', encoding="utf-8")
        return p

    def test_exact_transitive_closure_excludes_optional_sources_and_binary_cache(self):
        self.package("libs/mcp4cj")
        self.package("plugins/mcp")
        (self.root / "core/target").mkdir()
        (self.root / "core/target/stale.cj").write_text("stale")
        (self.root / "core/libold.so").write_bytes(b"binary")
        (self.root / "core/cjpm.lock").write_text("old optional graph")
        (self.root / "core/src/fixture_test.cj").write_text("package core\n")
        report = materialize(self.root, self.base / "minimal")
        workspace = tomllib.loads((self.base / "minimal/cjpm.toml").read_text()) ["workspace"]
        self.assertEqual(set(workspace["build-members"]), set(report["packages"]))
        self.assertEqual(workspace["test-members"], ["core"])
        self.assertTrue(set(workspace["test-members"]).issubset(workspace["build-members"]))
        self.assertEqual(set(report["packages"]), {"agent_minimal", "core"})
        self.assertEqual(report["status"], "SOURCE_INPUT_ONLY_NOT_BUILT")
        self.assertFalse((self.base / "minimal/libs").exists())
        self.assertFalse((self.base / "minimal/core/target").exists())
        self.assertFalse((self.base / "minimal/core/libold.so").exists())
        self.assertFalse((self.base / "minimal/core/cjpm.lock").exists())
        for item in report["files"]:
            data = (self.base / "minimal" / item["path"]).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), item["sha256"])

    def test_pinned_driver_toolchain_configuration_is_materialized_and_hashed(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        configuration = scripts / "ci_toolchain.env"
        configuration.write_bytes(b'AXYNDRA_CI_CANGJIE_VERSION=pinned-version\n')
        report = materialize(self.root, self.base / "minimal")
        copied = self.base / "minimal/scripts/ci_toolchain.env"
        self.assertEqual(copied.read_bytes(), configuration.read_bytes())
        entry = next(item for item in report["files"] if item["path"] == "scripts/ci_toolchain.env")
        self.assertEqual(entry["sha256"], hashlib.sha256(configuration.read_bytes()).hexdigest())

    def test_transitive_optional_dependency_rejected_before_output_creation(self):
        self.package("core", 'mcp4cj = { path = "../libs/mcp4cj" }')
        self.package("libs/mcp4cj")
        out = self.base / "minimal"
        with self.assertRaisesRegex(SourceBoundaryError, "forbidden"):
            materialize(self.root, out)
        self.assertFalse(out.exists())

    def test_aliased_optional_source_cannot_escape_name_check(self):
        self.package("core", 'foreign = { path = "../plugins/foreign" }')
        self.package("plugins/foreign")
        with self.assertRaisesRegex(SourceBoundaryError, "optional"):
            package_closure(self.root)

    def test_relative_path_escape_and_name_confusion_are_rejected(self):
        self.package("core", 'outside = { path = "../../outside" }')
        (self.base / "outside").mkdir()
        with self.assertRaises(SourceBoundaryError):
            package_closure(self.root)
        self.package("core", 'wrong = { path = "../agent_minimal" }')
        with self.assertRaisesRegex(SourceBoundaryError, "identity"):
            package_closure(self.root)

    def test_existing_output_is_never_reused_or_deleted(self):
        out = self.base / "existing"
        out.mkdir()
        marker = out / "target-old"
        marker.write_bytes(b"keep")
        with self.assertRaisesRegex(SourceBoundaryError, "never reused"):
            materialize(self.root, out)
        self.assertEqual(marker.read_bytes(), b"keep")

    def test_changed_input_has_new_recorded_hash(self):
        before = materialize(self.root, self.base / "before")
        (self.root / "core/src/main.cj").write_text("package changed\n")
        after = materialize(self.root, self.base / "after")
        def digest(report):
            return next(item["sha256"] for item in report["files"] if item["path"] == "core/src/main.cj")
        self.assertNotEqual(digest(before), digest(after))


    def test_optional_source_import_without_manifest_edge_is_rejected(self):
        (self.root / "core/src/main.cj").write_text("package core\nimport model_adapters.*\n", encoding="utf-8")
        with self.assertRaisesRegex(SourceBoundaryError, "forbidden source import"):
            materialize(self.root, self.base / "minimal")

    def test_product_and_business_packages_never_enter_minimal_closure(self):
        for package in ["agent_product", "model_adapters", "model_provider_runtime", "agent_skills", "lsp4cj", "dap4cj"]:
            with self.subTest(package=package):
                self.package("core", package + ' = { path = "../' + package + '" }')
                self.package(package)
                with self.assertRaisesRegex(SourceBoundaryError, "forbidden"):
                    package_closure(self.root)

    def neutral_model(self):
        self.package("agent_domain")
        self.package("agent_ports")
        self.package("vendor/oros/src/core", package_name="oros")
        self.package("vendor/oros/src/json/json_algorithms", 'oros = { path = "../../core" }', package_name="oros_json_algorithms")
        self.package("libs/json_support", 'oros_json_algorithms = { path = "../../vendor/oros/src/json/json_algorithms" }', package_name="json_support")
        dependencies = [
            'agent_domain = { path = "../agent_domain" }',
            'agent_ports = { path = "../agent_ports" }',
            'oros = { path = "../vendor/oros/src/core" }',
            'json_support = { path = "../libs/json_support" }',
        ]
        self.package("model_provider_runtime", "\n".join(dependencies))
        self.package("core", 'model_provider_runtime = { path = "../model_provider_runtime" }')

    def test_actual_neutral_model_boundary_is_source_only_and_generic(self):
        self.neutral_model()
        (self.root / "model_provider_runtime/src/main.cj").write_text(
            "package model_provider_runtime\nimport agent_domain.*\nimport agent_ports.*\nimport oros.json.*\nimport json_support.*\nimport std.sync.*\n", encoding="utf-8")
        report = materialize(self.root, self.base / "neutral")
        self.assertEqual(set(report["packages"]), {"agent_minimal", "core", "model_provider_runtime",
            "agent_domain", "agent_ports", "vendor/oros/src/core", "vendor/oros/src/json/json_algorithms",
            "libs/json_support"})
        self.assertEqual(report["status"], "SOURCE_INPUT_ONLY_NOT_BUILT")

    def test_fake_neutral_model_extra_vendor_dependency_is_rejected(self):
        self.neutral_model()
        with (self.root / "model_provider_runtime/cjpm.toml").open("a", encoding="utf-8") as stream:
            stream.write('model_adapters = { path = "../model_adapters" }\n')
        output = self.base / "neutral"
        with self.assertRaisesRegex(SourceBoundaryError, "forbidden neutral model dependency"):
            materialize(self.root, output)
        self.assertFalse(output.exists())

    def test_fake_neutral_model_undeclared_wire_import_is_rejected(self):
        self.neutral_model()
        for imported in ["llm4cj", "model_adapters", "provider_wire_hidden", "yjson", "yjson_support"]:
            with self.subTest(imported=imported):
                (self.root / "model_provider_runtime/src/main.cj").write_text(
                    "package model_provider_runtime\nimport " + imported + ".*\n", encoding="utf-8")
                output = self.base / "neutral"
                with self.assertRaisesRegex(SourceBoundaryError, "forbidden neutral model source import"):
                    materialize(self.root, output)
                self.assertFalse(output.exists())

    def test_branch_only_external_pin_cannot_claim_reproducible_source(self):
        self.package("core", 'remote = { git = "https://invalid.example/repo", branch = "main" }')
        with self.assertRaisesRegex(SourceBoundaryError, "branch-only"):
            package_closure(self.root)

    def test_extensionless_executable_and_native_stamp_are_not_copied(self):
        (self.root / "core/stale-worker").write_bytes(b"\x7fELF" + b"x"*32)
        (self.root / "core/libold.so.compiler-id").write_text("stale")
        materialize(self.root, self.base / "minimal")
        self.assertFalse((self.base / "minimal/core/stale-worker").exists())
        self.assertFalse((self.base / "minimal/core/libold.so.compiler-id").exists())

    def test_build_drivers_share_source_total_limit_before_output_creation(self):
        scripts=self.root / "scripts";scripts.mkdir()
        (scripts / "pinned_cangjie").write_bytes(b"x"*1024)
        output=self.base / "minimal"
        with patch("minimal_host_source.MAX_TOTAL_BYTES",1024):
            with self.assertRaisesRegex(SourceBoundaryError,"bounded total"):
                materialize(self.root,output)
        self.assertFalse(output.exists())

    def test_target_specific_optional_dependency_is_also_rejected(self):
        manifest=self.root / "core/cjpm.toml"
        with manifest.open('a',encoding='utf-8') as stream:
            stream.write('\n[target.x86_64-unknown-linux-gnu.dependencies]\nprogram_language = { git = "https://invalid.example/program", tag = "1.0.0" }\n')
        with self.assertRaisesRegex(SourceBoundaryError,"forbidden host dependency"):
            materialize(self.root,self.base / "minimal")

    def test_http_worker_inputs_materialize_without_entering_minimal_closure(self):
        worker_files = {
            "tools/http_worker/cjpm.toml": '[package]\nname = "http_worker"\n',
            "tools/http_worker/src/main.cj": "package http_worker\n",
            "libs/http_transport/cjpm.toml": '[package]\nname = "http_transport"\n',
            "libs/http_transport/src/http.cj": "package http_transport\n",
            "vendor/oros/src/platforms/linux/build_native.sh": "#!/bin/sh\n",
            "vendor/oros/src/providers/tls/build_native.sh": "#!/bin/sh\n",
            "vendor/oros/tests/consumer/native/tls_provider_abi.c": "int main(void){return 0;}\n",
            "vendor/oros/LICENSE": "license\n",
            "vendor/oros/THIRD_PARTY_NOTICES.md": "notices\n",
            "vendor/oros/third_party/public_suffix/LICENSE.MPL-2.0": "mpl\n",
            "vendor/oros/third_party/rfc7541/LICENSE": "apache\n",
            "scripts/prepare_oros_native.sh": "#!/bin/sh\n",
            "scripts/prepare_http_worker.sh": "#!/bin/sh\n",
        }
        for rel, content in worker_files.items():
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
        # Cache, compiled archives, and ELF binaries inside worker roots are excluded.
        (self.root / "tools/http_worker/target").mkdir(parents=True)
        (self.root / "tools/http_worker/target/stale.o").write_bytes(b"stale")
        (self.root / "libs/http_transport/libold.a").write_bytes(b"!<arch>x")
        (self.root / "tools/http_worker/stale-bin").write_bytes(b"\x7fELF" + b"x" * 16)

        out = self.base / "minimal-worker"
        report = materialize(self.root, out)
        self.assertEqual(set(report["packages"]), {"agent_minimal", "core"})
        for rel in worker_files:
            self.assertTrue((out / rel).is_file(), rel)
        self.assertFalse((out / "tools/http_worker/target").exists())
        self.assertFalse((out / "libs/http_transport/libold.a").exists())
        self.assertFalse((out / "tools/http_worker/stale-bin").exists())

        # Symlinks inside worker roots must be rejected before creating output.
        (self.root / "libs/http_transport/link.cj").symlink_to(self.root / "core/src/main.cj")
        bad_out = self.base / "minimal-symlink"
        with self.assertRaisesRegex(SourceBoundaryError, "symbolic link"):
            materialize(self.root, bad_out)
        self.assertFalse(bad_out.exists())

if __name__ == "__main__":
    unittest.main()
