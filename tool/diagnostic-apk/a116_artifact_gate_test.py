import io
import json
from pathlib import Path
import stat
import tempfile
import unittest
import warnings
import zipfile

from a116_artifact_gate import MAX_ZIP, artifact_name, canonical, digest, identity, metadata_ok, stage, verify_zip

RUN = '49851634745'
SHA = '77360ec3af1ec99694727a6d311d94706e926826'
DATA = b'inert candidate bytes for negative transport tests'


def fixture(expected, apk=DATA, add=(), receipt=None):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w', compression=zipfile.ZIP_STORED) as z:
        z.writestr('unsigned.apk', apk)
        z.writestr('receipt.json', receipt if receipt is not None else canonical(expected | {'sha256': digest(apk), 'bytes': len(apk)}))
        for n, v in add:
            z.writestr(n, v)
    return buf.getvalue()


class ArtifactTest(unittest.TestCase):
    def setUp(self):
        self.case = identity(RUN, '1', SHA, 'status', 'google')
        self.raw = fixture(self.case)
        self.meta = {'id': 123, 'workflow_run': {'id': int(RUN), 'head_sha': SHA, 'head_branch': 'main'},
                     'name': artifact_name(self.case), 'expired': False, 'digest': 'sha256:' + digest(self.raw),
                     'size_in_bytes': len(self.raw)}

    def accept(self, raw):
        return verify_zip(raw, self.case, digest(raw), digest(DATA))

    def test_positive_exact_payload(self):
        self.assertEqual(self.accept(self.raw), DATA)
        metadata_ok(self.meta, self.case, '123', digest(self.raw), len(self.raw))

    def test_stage_only_two_files(self):
        with tempfile.TemporaryDirectory() as scratch:
            p = Path(scratch) / 'data'; p.write_bytes(DATA)
            out = Path(scratch) / 'stage'
            self.assertEqual(stage(p, out, self.case), digest(DATA))
            self.assertEqual({x.name for x in out.iterdir()}, {'unsigned.apk', 'receipt.json'})

    def test_stage_rejects_symlink(self):
        with tempfile.TemporaryDirectory() as scratch:
            p = Path(scratch) / 'data'; p.write_bytes(DATA)
            link = Path(scratch) / 'link'; link.symlink_to(p)
            with self.assertRaises(OSError): stage(link, Path(scratch) / 'stage', self.case)

    def test_rejects_zip_digest_mismatch(self):
        with self.assertRaisesRegex(ValueError, 'ZIP digest'):
            verify_zip(self.raw, self.case, 'f' * 64, digest(DATA))

    def test_rejects_apk_substitution(self):
        with self.assertRaisesRegex(ValueError, 'APK digest'):
            self.accept(fixture(self.case, apk=b'wrong payload'))

    def test_rejects_wrong_case_or_attempt_receipt(self):
        for wrong in (self.case | {'mode': 'clean'}, self.case | {'flavor': 'fdroid'}, self.case | {'attempt': '2'}):
            with self.subTest(wrong=wrong), self.assertRaisesRegex(ValueError, 'receipt'):
                self.accept(fixture(wrong))

    def test_rejects_duplicate_or_path_entry(self):
        with warnings.catch_warnings():
            warnings.simplefilter('ignore')
            for name in ('unsigned.apk', '../unsigned.apk'):
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'members'):
                    self.accept(fixture(self.case, add=((name, b'bad'),)))

    def test_rejects_symlink_entry(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w') as z:
            link = zipfile.ZipInfo('unsigned.apk'); link.create_system = 3; link.external_attr = stat.S_IFLNK << 16
            z.writestr(link, DATA); z.writestr('receipt.json', b'ignored')
        with self.assertRaisesRegex(ValueError, 'unsafe'):
            self.accept(buf.getvalue())

    def test_rejects_stale_or_forged_metadata(self):
        for wrong in (self.meta | {'id': 999}, self.meta | {'expired': True}, self.meta | {'digest': 'sha256:a'},
                      self.meta | {'workflow_run': self.meta['workflow_run'] | {'id': 3}},
                      self.meta | {'workflow_run': self.meta['workflow_run'] | {'head_sha': 'f'*40}},
                      self.meta | {'workflow_run': self.meta['workflow_run'] | {'head_branch': 'candidate'}}):
            with self.subTest(wrong=wrong), self.assertRaises(ValueError):
                metadata_ok(wrong, self.case, '123', digest(self.raw), len(self.raw))

    def test_rejects_billing_cap_overage(self):
        oversized = self.meta | {'size_in_bytes': MAX_ZIP + 1}
        with self.assertRaisesRegex(ValueError, 'budget cap'):
            metadata_ok(oversized, self.case, '123', digest(self.raw), None)

    def test_rejects_extra_receipt_fields(self):
        valid = self.case | {'sha256': digest(DATA), 'bytes': len(DATA)}
        extra = json.dumps(valid | {'extra': 'not an allowed field'}).encode('ascii')
        with self.assertRaisesRegex(ValueError, 'receipt'):
            self.accept(fixture(self.case, receipt=extra))

    def test_rejects_non_first_attempt(self):
        with self.assertRaisesRegex(ValueError, 'attempt'):
            identity(RUN, '2', SHA, 'status', 'google')


if __name__ == '__main__':
    unittest.main()
