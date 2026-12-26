from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import backend
import helper_update as h


class HelperUpdate(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.writer = self.root / 'writer'
        self.old = b'old version'
        self.writer.write_bytes(self.old)
        self.writer.chmod(0o755)
        self.fixture = self.root / 'hook'
        self.fixture.write_bytes(b'unchanged')
        self.new = h.payload()
        self.companions = {str(self.fixture): h.digest(self.fixture.read_bytes())}
        self.enterContext(patch.multiple(h, WRITER=self.writer, COMPANIONS=self.companions,
                                         PREVIOUS={h.digest(self.old)}))
        read = h.read_regular
        self.enterContext(patch.object(h, 'read_regular', lambda p, **kw: read(p, system=False)))

    def run_program(self, data, fail=False):
        # Use only temporary files, without pkexec, under the test user's UID.
        cmd = h.command()
        self.assertEqual(cmd[:5], ['/usr/bin/pkexec', '/usr/bin/python3', '-I', '-S', '-c'])
        code = cmd[-1].replace('/usr/local/libexec/rog-helper-write-unlock-lighting', str(self.writer))
        code = code.replace('st_uid == 0', 'st_uid == os.getuid()')
        if fail:
            code = code.replace('check(installed(target) == current', 'check(False and installed(target) == current')
        self.assertNotIn('/usr/local/libexec/', code)
        return subprocess.run([*cmd[1:-1], code], input=data, capture_output=True)

    def test_update_and_backup(self):
        self.assertEqual(h.status(), 'outdated')
        result = self.run_program(self.new)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(h.status(), 'current')
        self.assertEqual((self.root / '.rog-helper-write-unlock-lighting.previous').read_bytes(), self.old)
        self.assertNotEqual(self.run_program(self.new).returncode, 0)

    def test_failed_verification_restores_original(self):
        self.assertNotEqual(self.run_program(self.new, fail=True).returncode, 0)
        self.assertEqual(self.writer.read_bytes(), self.old)

    def test_bad_payload_and_changed_boot_files(self):
        self.assertNotEqual(self.run_program(b'tampered').returncode, 0)
        self.fixture.write_bytes(b'changed')
        self.assertEqual(h.status(), 'review')
        self.assertNotEqual(self.run_program(self.new).returncode, 0)
        self.assertEqual(self.writer.read_bytes(), self.old)

    def test_missing_unknown_and_symlink_never_elevate(self):
        with patch.object(h.subprocess, 'run') as call:
            self.writer.unlink()
            self.assertEqual(h.status(), 'missing')
            with self.assertRaises(ValueError):
                h.update()
            self.writer.symlink_to(self.fixture)
            self.assertEqual(h.status(), 'review')
            self.writer.unlink()
            self.writer.write_bytes(b'other')
            self.writer.chmod(0o755)
            self.assertEqual(h.status(), 'review')
            with self.assertRaises(ValueError):
                h.update()
            call.assert_not_called()

    def test_decline_and_stale_readback(self):
        for rc in [126, 0]:
            with patch.object(h.subprocess, 'run', return_value=subprocess.CompletedProcess([], rc)) as call:
                with self.assertRaises(RuntimeError):
                    backend.action(['login-update-helper'])
                self.assertEqual(call.call_args.args[0], h.command())
                self.assertEqual(call.call_args.kwargs['input'], self.new)
                self.assertEqual(self.writer.read_bytes(), self.old)

    def test_installer_pins(self):
        script = (h.SCRIPTS / 'install-unlock-lighting.sh').read_text()
        for sha in [h.CURRENT, *self.companions_original]:
            self.assertIn('sha256="' + sha + '"', script)

    companions_original = tuple(h.COMPANIONS.values())
