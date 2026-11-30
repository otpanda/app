from pathlib import Path
import hashlib
root=Path(__file__).resolve().parents[2]
# Invoked after checkout. Dedicated branch may add only these two paths.
import subprocess
base='c8953ec72f967b3ad2a87ef11ae7fc6bd1364b1e'
changed=subprocess.check_output(['git','diff','--name-only',base,'HEAD'],cwd=root,text=True).splitlines()
assert changed
extras={'.github/workflows/'+n+'.yml' for n in ('check','extension-preview','native-recovery-check')}
assert all(p.startswith('tool/sensitive-private-qualification/') or p=='.github/workflows/sensitive-private-qualification.yml' or p in extras for p in changed),changed
for name in extras:
 original=subprocess.check_output(['git','show',f'{base}:{name}'],cwd=root,text=True)
 expected=original.replace("branches: ['**']","branches: ['**', '!qualify/sensitive-private-engine-h9']",1)
 assert expected!=original and (root/name).read_text()==expected
print('WILDCARD_EXCLUSION_PASS: only exact branch filter changed in three inherited wildcard workflows')
host=root/'tool/android-native/main/MainActivity.kt'
overlay=root/'tool/android_native_overlay.py'
for p in (host,overlay):
 before=subprocess.check_output(['git','show',f'{base}:{p.relative_to(root)}'],cwd=root)
 assert p.read_bytes()==before
print('ISOLATION_PASS: only dedicated qualification additions; production MainActivity/overlay byte-identical to baseline')
# No live keystore/store adapters or account configuration in fixture.
fixture=Path(__file__).parent
s=(fixture/'lib/fakes.dart').read_text()
assert 'no custody deletion' in s and 'no custody write' in s and 'no custody clear' in s
assert 'AndroidKeystoreAdapter' not in ''.join(p.read_text() for p in (fixture/'lib').rglob('*.dart'))
print('FIXTURE_SOURCE_CHECK: mutation-throwing adapters present; behavioral zero count asserted by engine test')
