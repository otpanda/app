from pathlib import Path
import subprocess
root=Path(__file__).resolve().parents[2]
base='486828f6f1833a1e202a266318ac0f37367a7d1a'
branch='qualify/sensitive-writer-fnf-w1'
h9="'!qualify/sensitive-private-engine-h9'"
changed=subprocess.check_output(['git','diff','--name-only',base,'HEAD'],cwd=root,text=True).splitlines()
assert changed
extras={'.github/workflows/'+n+'.yml' for n in ('check','extension-preview','native-recovery-check')}
assert all(p.startswith('tool/sensitive-writer-fnf-qualification/') or p=='.github/workflows/sensitive-writer-fnf-qualification.yml' or p in extras for p in changed),changed
for name in extras:
 original=subprocess.check_output(['git','show',f'{base}:{name}'],cwd=root,text=True)
 assert h9 in original
 expected=original.replace(h9,h9+", '!"+branch+"'",1)
 assert expected!=original and (root/name).read_text()==expected
print('WILDCARD_EXCLUSION_PASS: only the exact branch filter changed in three inherited wildcard workflows')
# Baseline native sources used by the fixture, and production files, must be byte-identical.
for p in ['tool/sensitive-private-qualification','tool/android-native/main/MainActivity.kt','tool/android_native_overlay.py']:
 subprocess.check_call(['git','diff','--quiet',base,'HEAD','--',p],cwd=root)
print('ISOLATION_PASS: baseline native/H9/H13 sources and production MainActivity/overlay byte-identical to',base)
