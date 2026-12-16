import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from a116_verify_artifacts import check_artifact


class ArtifactCheck(unittest.TestCase):
    def setUp(self):
        d = TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.directory = Path(d.name)
        self.apk = self.directory / 'otpanda-android-1.0.0a1.16.1-google.apk'
        self.apk.write_bytes(b'fixture bytes')
        self.sha = self.directory / (self.apk.name + '.sha256')
        self.digest = hashlib.sha256(self.apk.read_bytes()).hexdigest()
        self.sha.write_text(f'{self.digest}  {self.apk.name}\n')

    def test_exact_checksum(self):
        self.assertEqual(check_artifact(self.directory, 'google', 1), self.apk)
        self.apk.write_bytes(b'wrong bytes')
        with self.assertRaises(ValueError):
            check_artifact(self.directory, 'google', 1)

    def test_refuse_wrong_name_or_extra_entries(self):
        with self.assertRaises(ValueError):
            check_artifact(self.directory, 'fdroid', 1)
        (self.directory / 'extra').touch()
        with self.assertRaises(ValueError):
            check_artifact(self.directory, 'google', 1)

    def test_refuse_symlink_or_checksum_redirect(self):
        self.sha.write_text(f'{self.digest}  ../../apk\n')
        with self.assertRaises(ValueError):
            check_artifact(self.directory, 'google', 1)
        self.sha.unlink()
        self.sha.symlink_to(self.apk)
        with self.assertRaises(ValueError):
            check_artifact(self.directory, 'google', 1)


if __name__ == '__main__':
    unittest.main()
