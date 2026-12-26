#!/usr/bin/env python3
import importlib.util
from pathlib import Path
import tempfile
import unittest


spec = importlib.util.spec_from_file_location(
    'cache_key', Path(__file__).with_name('android-release-gradle-cache-key.py')
)
cache_key = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cache_key)


class ReleaseGradleCacheKeyTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for name in cache_key.RELEASE_GRADLE_INPUTS:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)

        self.workflow = self.root / '.github/workflows/release.yml'
        self.workflow.parent.mkdir(parents=True, exist_ok=True)
        self.workflow.write_text("env:\n  FLUTTER_VERSION: '3.50.1'\njobs:\n  android: {}\n")

    def fingerprint(self, flavor='google'):
        return cache_key.fingerprint(self.root, flavor, cache_key.release_flutter_version(self.root))

    def test_stable_per_flavor_and_distinct_across_flavors(self):
        self.assertEqual(self.fingerprint(), self.fingerprint())
        self.assertNotEqual(self.fingerprint(), self.fingerprint('fdroid'))

    def test_all_graph_and_toolchain_inputs_invalidate(self):
        before = self.fingerprint()
        for name in cache_key.RELEASE_GRADLE_INPUTS:
            with self.subTest(name=name):
                path = self.root / name
                path.write_text(name + '\nchanged')
                self.assertNotEqual(before, self.fingerprint())
                path.write_text(name)
        self.assertEqual(before, self.fingerprint())

    def test_ignores_generated_and_signing_files(self):
        before = self.fingerprint()
        for name in ('signing.properties', 'release.jks', 'android/local.properties'):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('not part of the dependency fingerprint')
        self.assertEqual(before, self.fingerprint())

    def test_pubspec_app_version_does_not_split_release_keys(self):
        pubspec = self.root / 'pubspec.yaml'
        pubspec.write_text('version: 1.0.0+1\ndependencies:\n  example: 1.0.0\n')
        before = self.fingerprint()
        pubspec.write_text('version: 1.0.1+2\ndependencies:\n  example: 1.0.0\n')
        self.assertEqual(before, self.fingerprint())

    def test_release_flutter_pin_is_the_only_workflow_input(self):
        before = self.fingerprint()
        text = self.workflow.read_text()
        self.workflow.write_text(text.replace('android: {}', 'android: {secret: ignored}'))
        self.assertEqual(before, self.fingerprint())
        self.workflow.write_text(text.replace('3.50.1', '3.50.2'))
        self.assertNotEqual(before, self.fingerprint())
        for invalid in (text.replace("'3.50.1'", 'stable'), text.replace('jobs:', '  FLUTTER_VERSION: stable\njobs:')):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.workflow.write_text(invalid)
                self.fingerprint()

    def test_invalid_flavor_or_missing_input_fails(self):
        with self.assertRaises(ValueError):
            self.fingerprint('debug')
        (self.root / 'pubspec.lock').unlink()
        with self.assertRaises(FileNotFoundError):
            self.fingerprint()


if __name__ == '__main__':
    unittest.main()
