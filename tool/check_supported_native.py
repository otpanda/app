"""Prevent supported native features becoming opt-in release switches again."""
from pathlib import Path
names=['NATIVE_'+'SIGNIN','NATIVE_'+'ENTRY_EDIT_ENABLED','NATIVE_'+'SETTINGS_ENABLED','NATIVE_'+'ENTRY_DOMAINS_ENABLED']
for root in ['lib','test','integration_test','tool','.github','android','ios','linux','macos','windows','docs','fastlane']:
 for p in Path(root).rglob('*'):
  if not p.is_file() or p.name=='check_supported_native.py' or p.suffix not in {'.dart','.sh','.yml','.yaml','.md','.py','.json','.gradle','.kts','.kt','.rb','.properties'}:continue
  text=p.read_text()
  assert not any(name in text for name in names),f'obsolete supported-feature switch: {p}'
source=Path('lib/native/native_root_io.dart').read_text()
assert 'NativeBrowserFallback' not in source
assert 'settingsEnabled: true' in source and 'entryEditEnabled: true' in source and 'entryDomainsEnabled: true' in source
print('Supported native features have no opt-in build switches')

# Planned features have no per-platform remember-to-enable step. Permanent
# exclusions (for example web seed storage) and runtime auth checks are distinct.
readiness = ['SHARING_'+'ENABLED', 'TOTP_IMPORT_'+'ENABLED', 'TOTP_EXPORT_'+'ENABLED', 'NATIVE_AUTH_'+'ENABLED', 'OTPANDA_BATCH_'+'ENABLED']
for root in ['lib', '.github/workflows']:
 for p in Path(root).rglob('*'):
  if p.is_file() and p.suffix in {'.dart', '.yml', '.yaml'}:
   assert not any(n in p.read_text() for n in readiness), f'planned feature readiness switch: {p}'
assert 'const sharingEnabled=true;' in Path('tool/session-bootstrap.js').read_text()
print('Planned features need no readiness switch or separate activation list')
