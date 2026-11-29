import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("compat_runner", Path(__file__).parents[1] / "scripts/compat_disposable.py")
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class StartupSecurity(unittest.TestCase):
    def test_configuration_is_rejected_before_version_executes(self):
        for name in (".yarnrc.yml", ".yarnrc", ".npmrc", ".pnpmfile.cjs"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                cwd = Path(tmp)
                (cwd / name).write_text("untrusted configuration")
                with mock.patch.object(runner.subprocess, "run") as execute:
                    with self.assertRaises(RuntimeError):
                        runner.without_scripts(["yarn", "install"], cwd)
                    execute.assert_not_called()

    def test_configuration_above_the_untrusted_root_is_the_users(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            (home / ".yarnrc").write_text("lastUpdateCheck 1")
            source = home / "work" / "suite" / "source"
            pkg = source / "pkg"
            pkg.mkdir(parents=True)
            args, env = runner.without_scripts(["npm", "install"], pkg, source.parent)
            self.assertIn("--ignore-scripts", args)
            (source / ".npmrc").write_text("untrusted configuration")
            with self.assertRaises(RuntimeError):
                runner.without_scripts(["npm", "install"], pkg, source.parent)

    def test_install_disables_project_manager_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            args, env = runner.without_scripts(["npm", "install"], Path(tmp))
            self.assertIn("--ignore-scripts", args)
            self.assertEqual(env["COREPACK_ENABLE_PROJECT_SPEC"], "0")
            self.assertEqual(env["NODE_OPTIONS"], "")


if __name__ == "__main__":
    unittest.main()
