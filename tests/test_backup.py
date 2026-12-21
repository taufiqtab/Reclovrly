import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'backup-db.sh'
BASH = shutil.which('bash') if os.name != 'nt' else 'C:/Program Files/Git/bin/bash.exe'


def shell_path(path):
    value = path.as_posix()
    return '/' + value[0].lower() + value[2:] if os.name == 'nt' else value


class BackupTests(unittest.TestCase):
    def run_backup(self, targets='mysql|docker|dummy|backup|dummy|app_db', *, dump_ok=True, rename_ok=True, upload_ok=True, retention='30', remote='dummy:backups', directory_ok=True):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'backup-db.sh').write_bytes(SCRIPT.read_bytes())
            binary = root / 'bin'
            binary.mkdir()
            fixture = root / 'dump.sql'
            footer = '--\n-- PostgreSQL database dump complete\n--\n\n\\unrestrict TestKey\n\n' if targets.startswith('postgres') else '-- Dump completed on 2026-12-21\n'
            fixture.write_text(footer, encoding='utf-8')
            mocks = {
                'docker': 'if [ "$TEST_DUMP_OK" != yes ]; then exit 1; fi\ncat "$TEST_FIXTURE"\n',
                'rclone': 'printf "%s\\n" "$*" >> "$TEST_CALLS"\nif [ "$1" = move ] && [ "$TEST_UPLOAD_OK" != yes ]; then exit 1; fi\n',
                'flock': 'exit 0\n',
                'hostname': 'printf "%s\\n" test-host\n',
                'ionice': 'shift\nexec "$@"\n',
                'curl': 'exit 22\n',
            }
            if not rename_ok:
                mocks['mv'] = 'exit 1\n'
            if not directory_ok:
                mocks['mkdir'] = 'exit 1\n'
            for name, body in mocks.items():
                file = binary / name
                file.write_text('#!/bin/sh\n' + body, encoding='utf-8')
                file.chmod(0o700)
            local = root / 'data'
            calls = root / 'calls'
            config = f'''export PATH='{shell_path(binary)}':$PATH
LOCAL_DIR='{shell_path(local)}'
COMPRESS=false
RCLONE_REMOTE='{remote}'
RETENTION_DAYS={retention}
BACKUP_TARGETS='{targets}'
export TEST_DUMP_OK={'yes' if dump_ok else 'no'}
export TEST_UPLOAD_OK={'yes' if upload_ok else 'no'}
export TEST_FIXTURE='{shell_path(fixture)}'
export TEST_CALLS='{shell_path(calls)}'
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
'''
            (root / '.env').write_text(config, encoding='utf-8')
            result = subprocess.run([BASH, str(root / 'backup-db.sh')], capture_output=True, text=True, encoding='utf-8', timeout=20)
            operations = calls.read_text().splitlines() if calls.exists() else []
            files = list(local.glob('*.sql'))
            modes = [file.stat().st_mode & 0o777 for file in files]
            return result, operations, modes

    def test_valid_postgres_footer_is_accepted(self):
        result, calls, _ = self.run_backup('postgres|docker|dummy|postgres|dummy|app_db')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(any(call.startswith('move ') for call in calls))

    def test_failed_dump_never_runs_retention(self):
        result, calls, _ = self.run_backup(dump_ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(call.startswith('delete ') for call in calls), calls)

    def test_failed_rename_is_not_success(self):
        result, calls, _ = self.run_backup(rename_ok=False)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(call.startswith('delete ') for call in calls), calls)

    def test_empty_targets_are_rejected_before_upload(self):
        result, calls, _ = self.run_backup('')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    def test_invalid_mode_is_rejected_before_upload(self):
        result, calls, _ = self.run_backup('mysql|dokcer|dummy|backup|dummy|app_db')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    def test_zero_retention_is_rejected_before_upload(self):
        result, calls, _ = self.run_backup(retention='0')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    def test_local_remote_is_rejected(self):
        result, calls, _ = self.run_backup(remote='/tmp/not-a-remote')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    def test_failed_directory_setup_stops_backup(self):
        result, calls, _ = self.run_backup(directory_ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])

    def test_failed_upload_never_runs_retention(self):
        result, calls, _ = self.run_backup(upload_ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(call.startswith('delete ') for call in calls), calls)

    def test_successful_backup_runs_scoped_retention(self):
        result, calls, _ = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        deletion = next(call for call in calls if call.startswith('delete '))
        self.assertIn('--include', deletion)
        self.assertNotIn('--drive-use-trash=false', deletion)

    def test_duplicate_targets_are_rejected_before_upload(self):
        target = 'mysql|docker|dummy|backup|dummy|app_db'
        result, calls, _ = self.run_backup(target + '\n' + target)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    def test_invalid_ports_are_rejected_before_upload(self):
        for port in ['0', '65536', 'wrong']:
            with self.subTest(port=port):
                result, calls, _ = self.run_backup('mysql|host|127.0.0.1:' + port + '|backup|dummy|app_db')
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(calls, [])

    def test_database_path_escape_is_rejected_before_upload(self):
        result, calls, _ = self.run_backup('mysql|docker|dummy|backup|dummy|../app_db')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    def test_extra_fields_are_rejected_before_upload(self):
        result, calls, _ = self.run_backup('mysql|docker|dummy|backup|dummy|app_db|extra')
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(calls, [])

    @unittest.skipIf(os.name == 'nt', 'POSIX file permissions require Linux')
    def test_dump_is_private(self):
        result, _, modes = self.run_backup()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(modes, [0o600])


if __name__ == '__main__':
    unittest.main()

