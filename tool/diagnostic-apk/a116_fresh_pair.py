"""Fixed a1.16 fresh .3 diagnostic and .4 clean-exit pair; no normal release is issued."""
import argparse
import sys

BASE_SOURCE = '1d7fd37c2ad6c737d40034c9e2f20ff8f2526c95'
PANEL_SOURCE = 'e5e29829385e0c5e68c8e994cc40ca7bd165fe2a'
BASE_NAME = '1.0.0a1.16'
BASE_CODE = 2026112684


def plan(mode, first_future_normal, run, attempt):
    if (run, attempt) != ('1', '1'):
        raise ValueError('one-off version slots cannot be reissued')
    if type(first_future_normal) is not int or not BASE_CODE + 4 < first_future_normal <= 2_100_000_000:
        raise ValueError('normal releases must clear both diagnostic slots')
    if mode == 'status':
        return dict(source=PANEL_SOURCE, version=f'{BASE_NAME}.3', code=BASE_CODE + 3, flag='true')
    if mode == 'clean':
        return dict(source=BASE_SOURCE, version=f'{BASE_NAME}.4', code=BASE_CODE + 4, flag='false')
    raise ValueError('unknown build mode')


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('--mode', required=True)
    p.add_argument('--floor', required=True, type=int)
    p.add_argument('--run', required=True)
    p.add_argument('--attempt', required=True)
    a = p.parse_args()
    try:
        for name, value in plan(a.mode, a.floor, a.run, a.attempt).items():
            print(f'{name}={value}')
    except ValueError as error:
        sys.exit(str(error))
