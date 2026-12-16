import json
import os
from pathlib import Path
import tempfile
import unittest

from a116_private_gate import MATRIX, gate, stage

RUN = '100:1:b61b2413b83523d901c86c7cb4c9737a0e35922a'
STALE = RUN.replace(':1:', ':2:')


class PrivateGateTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.handoff = self.root / 'handoff'
        self.handoff.mkdir()
        for mode, flavor in MATRIX:
            inbox = self.root / f'inbox-{mode}-{flavor}'
            inbox.mkdir()
            (inbox / 'candidate.bin').write_bytes(f'inert fixture {mode} {flavor}'.encode())
            stage(inbox, self.handoff, RUN, mode, flavor)

    def test_all_four(self):
        self.assertEqual([(r['mode'], r['flavor']) for r in gate(self.handoff, RUN)], list(MATRIX))

    def test_fails_when_missing(self):
        (self.handoff / 'clean-google.bin').unlink()
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_fails_with_extra(self):
        (self.handoff / 'other.bin').touch()
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_fails_if_bytes_changed(self):
        (self.handoff / 'clean-google.bin').write_bytes(b'wrong data')
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_fails_if_swapped(self):
        (self.handoff / 'clean-google.bin').write_bytes((self.handoff / 'status-google.bin').read_bytes())
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_fails_on_stale_run_or_attempt(self):
        with self.assertRaises(ValueError):
            gate(self.handoff, STALE)

    def test_fails_with_wrong_source(self):
        f = self.handoff / 'clean-google.json'
        receipt = json.loads(f.read_text())
        receipt['source'] = 'c' * 40
        f.write_text(json.dumps(receipt, sort_keys=True))
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_fails_on_reused_payload_even_after_receipt_restaged(self):
        (self.handoff / 'clean-google.bin').unlink()
        (self.handoff / 'clean-google.json').unlink()
        stage(self.root / 'inbox-status-google', self.handoff, RUN, 'clean', 'google')
        with self.assertRaisesRegex(ValueError, 'reused payload'):
            gate(self.handoff, RUN)

    def test_fails_on_symlink(self):
        f = self.handoff / 'clean-google.bin'
        f.unlink()
        f.symlink_to(self.root / 'inbox-clean-google' / 'candidate.bin')
        with self.assertRaises(OSError):
            gate(self.handoff, RUN)

    def test_fails_on_fifo(self):
        f = self.handoff / 'clean-google.bin'
        f.unlink()
        os.mkfifo(f)
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_fails_on_hardlink(self):
        f = self.handoff / 'clean-google.bin'
        f.unlink()
        f.hardlink_to(self.root / 'inbox-clean-google' / 'candidate.bin')
        with self.assertRaises(ValueError):
            gate(self.handoff, RUN)

    def test_stage_cannot_replace_existing(self):
        with self.assertRaises(ValueError):
            stage(self.root / 'inbox-clean-google', self.handoff, RUN, 'clean', 'google')


if __name__ == '__main__':
    unittest.main()
