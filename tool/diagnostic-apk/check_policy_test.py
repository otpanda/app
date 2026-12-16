import copy
import unittest

from check_policy import decide

APPROVED = 'a' * 40
OTHER = 'b' * 40
REQUEST = dict(repo='otpanda/app', event='workflow_dispatch',
               ref='refs/heads/main', sha=APPROVED, suffix='1', flavor='google')
RECORD = dict(commit=APPROVED, normal_name='1.0.0a1.16', normal_code=2026112684,
              following_normal_code=2026112700, suffix=1)


class Gate(unittest.TestCase):
    def setUp(self):
        self.policy = {'schema': 1, 'approved': [copy.deepcopy(RECORD)]}

    def test_exact_source_and_version(self):
        issued = decide(self.policy, **REQUEST)
        self.assertEqual(issued, {'sha': APPROVED, 'name': '1.0.0a1.16.1',
                                  'code': 2026112685, 'flavor': 'google'})
        self.assertEqual(decide(self.policy, **(REQUEST | {'flavor': 'fdroid'}))['code'], issued['code'])

    def test_unapproved_input(self):
        for diff in ({'sha': OTHER}, {'sha': 'diagnostic/my-branch'}, {'sha': 'a' * 12},
                     {'repo': 'fork/app'}, {'event': 'push'}, {'event': 'pull_request_target'},
                     {'ref': 'refs/heads/diagnostic/demo'}, {'ref': 'refs/tags/v1.0.0a1.16'},
                     {'suffix': '2'}, {'suffix': '0'}, {'suffix': '01'}, {'suffix': '100'},
                     {'suffix': '1\ncode=1'}, {'flavor': 'other'}):
            with self.subTest(diff=diff), self.assertRaises(ValueError):
                decide(self.policy, **(REQUEST | diff))

    def test_empty_allowlist(self):
        self.policy['approved'].clear()
        with self.assertRaises(ValueError):
            decide(self.policy, **REQUEST)

    def test_next_release_collision(self):
        self.policy['approved'][0]['following_normal_code'] = 2026112685
        with self.assertRaises(ValueError):
            decide(self.policy, **REQUEST)

    def test_duplicate_allocation(self):
        self.policy['approved'].append(RECORD | {'commit': OTHER})
        with self.assertRaises(ValueError):
            decide(self.policy, **REQUEST)

    def test_over_cap(self):
        self.policy['approved'][0]['following_normal_code'] = 2100000001
        with self.assertRaises(ValueError):
            decide(self.policy, **REQUEST)


if __name__ == '__main__':
    unittest.main()
