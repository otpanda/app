import copy
import json
from pathlib import Path
import unittest
from check_release_capabilities import blockers


class ReleaseCapabilityGateTest(unittest.TestCase):
    def setUp(self):
        self.data = json.loads(Path(__file__).with_name('release-capabilities.json').read_text())

    def test_current_gap_is_not_publishable(self):
        failures = blockers(self.data)
        self.assertTrue(any('paused' in p for p in failures))
        self.assertTrue(any('android-google: totp-export' in p for p in failures))
        self.assertTrue(any('linux: workspace' in p for p in failures))

    def test_cannot_erase_targets_or_capabilities(self):
        self.data['requiredTargets'] = ['web']
        self.data['requiredCapabilities'] = []
        failures = blockers(self.data)
        self.assertTrue(any('target set' in p for p in failures))
        self.assertTrue(any('capabilities were changed' in p for p in failures))

    def test_self_attestation_does_not_unpause(self):
        self.data['publishingPaused'] = False
        for target in self.data['requiredTargets']:
            self.data['targets'][target] = {c: 'qualified' for c in self.data['requiredCapabilities']}
        self.assertTrue(any('evidence verifier' in p for p in blockers(self.data)))


if __name__ == '__main__':
    unittest.main()
