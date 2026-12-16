import unittest
from a116_fresh_pair import plan
from a116_triplet import plan as old_plan


class FreshPair(unittest.TestCase):
    def test_sources_unchanged_and_versions_disjoint(self):
        for mode, suffix, code, flag in [('status', 3, 2026112687, 'true'), ('clean', 4, 2026112688, 'false')]:
            with self.subTest(mode=mode):
                original = old_plan(mode, 2026112700, '1', '1')
                result = plan(mode, 2026112700, '1', '1')
                self.assertEqual(result, dict(source=original['source'], version=f'1.0.0a1.16.{suffix}', code=code, flag=flag))
                self.assertGreater(result['code'], original['code'])

    def test_refuse_another_run_attempt_or_floor_collision(self):
        for args in [('status', 2026112700, '2', '1'), ('clean', 2026112700, '1', '2'),
                     ('status', 2026112688, '1', '1'), ('clean', 2026112687, '1', '1'),
                     ('status', 2100000001, '1', '1'), ('alternate', 2026112700, '1', '1')]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                plan(*args)


if __name__ == '__main__':
    unittest.main()
