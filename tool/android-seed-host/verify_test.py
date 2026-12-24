#!/usr/bin/env python3
"""Verifier controls with synthetic logs, not Android evidence."""
from pathlib import Path
import tempfile,subprocess,sys
v=Path(__file__).with_name('verify.py')
common=['install_id_valid','signature_verifies','wrong_key_refused','phase_complete']
labels={'create':common+['fresh_owner','enroll_public_only','install_mismatch_refused','fresh_provable','typed_batch_sign','typed_batch_skip','typed_batch_finish','sealed_tamper_refused','tamper_no_custody','sealed_open_complete','sealed_rfc_code','workspace_one_create','workspace_retry_no_create','workspace_database_open','workspace_encrypted_disk','workspace_local_code','workspace_snapshot_replay','manual_marker_initially_absent','manual_marker_written','atomic_confirmed_enrollment','buffered_keys_not_visible'],'restart':common+['install_survives_restart','durable_key_state_after_restart','durable_discovery','erase_complete','erase_no_active_key','shared_custody_disabled','install_survives_erase','sealed_restart_code','sealed_erased_unusable','workspace_cold_scope','workspace_database_open','workspace_cold_metadata','workspace_local_code','workspace_lock_hides','workspace_disabled_discovery_refused','workspace_snapshot_replay','workspace_changed_replay_refused','workspace_unsupported_preserved','manual_marker_survives_process_death','abandoned_keys_absent_after_death','atomic_confirmed_enrollment_survives','older_manual_clear_refused','atomic_bad_final_batch_refused','bad_final_batch_publishes_nothing','atomic_two_local_codes_usable','completed_manual_marker_cleared'],'atomic-reopen':['install_id_valid','phase_complete','atomic_codes_survive_process_death','cleared_manual_marker_survives_death'],
 'receipt-create':['install_id_valid','phase_complete','receipt_one_create','receipt_workspace_opened','receipt_enrollment_confirmed','receipt_pending_not_complete','receipt_write_does_not_clear_marker'],
 'receipt-recover':['install_id_valid','phase_complete','receipt_namespace_mismatch_refused','receipt_device_mismatch_refused','receipt_matches_after_process_death','receipt_actual_local_codes','receipt_marker_cleared_after_proof'],
 'receipt-final':['install_id_valid','phase_complete','recovered_marker_stays_clear','recovered_local_codes_remain'],
 'empty-complete':['install_id_valid','phase_complete','nonempty_catalog_refuses_empty_setup','empty_catalog_before_completion','empty_scope_enabled_without_keys'],
 'empty-reopen':['install_id_valid','phase_complete','empty_setup_survives_process_death','empty_setup_refuses_other_device'],
 'empty-fresh':['install_id_valid','phase_complete','fresh_empty_catalog','fresh_scope_enabled_without_keys']}
with tempfile.TemporaryDirectory() as t:
 p=Path(t)
 def reset():
  (p/'commit.txt').write_text('0'*40)
  (p/'flavor.txt').write_text('google')
  (p/'apk-sha256.txt').write_text(f'{"a"*64}  build/app-google-debug.apk\n{"a"*64}  out/installed.apk\n')
  for i,(phase,ls) in enumerate(labels.items()):
   (p/f'pid-{phase}.txt').write_text(str(101+i))
   (p/f'{phase}.log').write_text('\n'.join(f'CHECK {x} true' for x in ls))
   (p/f'crash-{phase}.txt').write_text('')
   (p/f'ui-{phase}.xml').write_text('<node text="'+('Synthetic offline service 94287082' if phase == 'create' else 'Synthetic seed host check')+'"/>')
 def ok():return subprocess.run([sys.executable,str(v),t,'0'*40,'google'],capture_output=True).returncode==0
 reset();assert ok()
 (p/'pid-atomic-reopen.txt').write_text('101');assert not ok()
 reset();(p/'commit.txt').write_text('b'*40);assert not ok()
 reset();(p/'flavor.txt').write_text('fdroid');assert not ok()
 reset();(p/'apk-sha256.txt').write_text(f'{"a"*64}  build/app-google-debug.apk\n{"b"*64}  out/installed.apk\n');assert not ok()
 for phase,ls in labels.items():
  for label in ls:
   reset(); f=p/f'{phase}.log';f.write_text(f.read_text().replace(f'CHECK {label} true',''));assert not ok()
   reset();f.write_text(f.read_text()+f'\nCHECK {label} true');assert not ok()
  reset();f=p/f'{phase}.log';f.write_text(f.read_text()+'\nCHECK phase_failed false');assert not ok()
  # A named refusal is still a failed phase, and the message has to name it.
  reset();f=p/f'{phase}.log';f.write_text(f.read_text()+'\nCHECK phase_error_denied true')
  r=subprocess.run([sys.executable,str(v),t,'0'*40,'google'],capture_output=True,text=True)
  assert r.returncode!=0 and f'{phase}: app reported phase_error_denied' in r.stderr, r.stderr
  reset();(p/f'crash-{phase}.txt').write_text('FATAL EXCEPTION');assert not ok()
  reset();(p/f'ui-{phase}.xml').write_text('<node text="missing fixture"/>');assert not ok()
  for anr in ["isn't responding", 'is not responding']:
   reset();(p/f'ui-{phase}.xml').write_text(f'<node text="Synthetic seed host check"/><node text="Pixel Launcher {anr}"/>');assert not ok()
 print('PASS verifier negative controls: every missing/duplicate label, wrong app digest/flavor/commit, failed check, Android crash/ANR')
