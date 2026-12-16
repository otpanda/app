import unittest
from a116_triplet import BASE_SOURCE, PANEL_SOURCE, plan


class OneOff(unittest.TestCase):
    def test_pair(self):
        status, clean = (plan(m, 2026112700, '1', '1') for m in ('status', 'clean'))
        self.assertEqual(status, dict(source=PANEL_SOURCE, version='1.0.0a1.16.1', code=2026112685, flag='true'))
        self.assertEqual(clean, dict(source=BASE_SOURCE, version='1.0.0a1.16.2', code=2026112686, flag='false'))
        self.assertNotEqual(status['source'], clean['source'])

    def test_refuse_retries_collisions_and_unknown_mode(self):
        for args in (('status', 2026112700, '2', '1'), ('status', 2026112700, '1', '2'),
                     ('clean', 2026112686, '1', '1'), ('clean', 2026112685, '1', '1'),
                     ('clean', 2100000001, '1', '1'), ('foo', 2026112700, '1', '1')):
            with self.subTest(args=args), self.assertRaises(ValueError):
                plan(*args)


if __name__ == '__main__':
    unittest.main()
