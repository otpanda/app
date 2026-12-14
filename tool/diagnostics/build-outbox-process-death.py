"""Build only the exact workspace-store sources and their SQLCipher dependency."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
files = [
    "lib/session_contract.dart",
    *(f"lib/offline_totp/{name}.dart" for name in (
        "durable_workspace_edits", "durable_workspace_sync_store",
        "encrypted_workspace_database", "native_workspace_snapshot",
        "workspace_bootstrap", "workspace_edit_journal", "workspace_sync_pause",
        "workspace_sync_pump",
    )),
    "test/offline_totp/support/outbox_support.dart",
    "tool/diagnostics/outbox_process_death.dart",
]
dart = shutil.which("dart")
if dart is None:
    raise SystemExit("Pinned Flutter SDK's Dart is not on PATH")

with tempfile.TemporaryDirectory(prefix="otpanda-outbox-build-") as temp:
    project = Path(temp)
    for relative in files:
        destination = project / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / relative, destination)
    (project / "pubspec.yaml").write_text(
        "name: otpanda_client\n"
        "environment:\n  sdk: ^3.14.0\n"
        "dependencies:\n  sqlite3: 3.9.2\n"
        "hooks:\n  user_defines:\n    sqlite3:\n      source: sqlcipher\n",
        encoding="utf-8",
    )
    subprocess.run([dart, "pub", "get"], check=True, cwd=project, timeout=120)

    def locked_packages(lock):
        return {
            match.group(1): match.groups()[1:]
            for match in re.finditer(
                r'^  ([\w]+):\n(?:    .*\n|      .*\n)*?'
                r'^      sha256: "?([0-9a-f]{64})"?\n'
                r'(?:      .*\n|    .*\n)*?^    version: "([^"\n]+)"',
                lock.read_text(encoding="utf-8"), re.MULTILINE,
            )
        }

    exact = locked_packages(root / "pubspec.lock")
    selected = locked_packages(project / "pubspec.lock")
    if "sqlite3" not in selected or not selected.items() <= exact.items():
        mismatch = sorted(name for name, value in selected.items() if exact.get(name) != value)
        raise SystemExit(f"Diagnostic dependencies differ from exact commit: {mismatch}")
    print(f"Verified {len(selected)} hosted dependency versions and hashes against the pinned commit")
    subprocess.run([dart, "build", "cli", "-t", files[-1], "-o", "output"],
                   check=True, cwd=project, timeout=180)
    executable = project / "output" / "bundle" / "bin" / (
        "outbox_process_death.exe" if sys.platform == "win32" else "outbox_process_death"
    )
    subprocess.run([str(executable)], check=True, cwd=project, timeout=110)
