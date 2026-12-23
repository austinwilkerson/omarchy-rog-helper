import contextlib
import json
import unittest
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from contextlib import ExitStack
from unittest import mock
from unittest.mock import patch
import backend
from button_listener import matches_frame

class Validation(unittest.TestCase):
 def test_theme_role_requires_a_small_regular_file(self):
  with tempfile.TemporaryDirectory() as tmp, patch.object(backend, 'STATE_DIR', Path(tmp)):
   role = Path(tmp)/'keyboard-theme-role'
   os.mkfifo(role)
   self.assertEqual(backend.keyboard_theme_role(), '')
   role.unlink()
   role.write_text('accent' + ' '*40)
   self.assertEqual(backend.keyboard_theme_role(), '')
   role.write_text('accent\n')
   self.assertEqual(backend.keyboard_theme_role(), 'accent')

 def test_explicit_clipboard_read_limits_input_and_reaps_provider(self):
  popen = subprocess.Popen
  for data, expected in [(b'#aBc123', '#abc123'), (b'#aBc123\n', None), (b'', None)]:
   with self.subTest(data=data):
    child = popen([sys.executable, '-c', 'import sys; sys.stdout.buffer.write(' + repr(data) + ')'],
                  stdout=subprocess.PIPE)
    with patch.object(backend.subprocess, 'Popen', return_value=child):
     self.assertEqual(backend.clipboard_color(), expected)
    self.assertIsNotNone(child.poll())

 def test_idle_clipboard_provider_is_reaped_at_deadline(self):
  child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(5)'],
                           stdout=subprocess.PIPE)
  with patch.object(backend.subprocess, 'Popen', return_value=child):
   self.assertIsNone(backend.clipboard_color())
  self.assertIsNotNone(child.poll())

 def test_button_requires_scan_and_press(self):
  self.assertTrue(matches_frame([(4,4,0xffff01),(1,202,1)]))
  for frame in [[(4,4,233),(1,240,1)],[(1,202,1)],[(4,4,0xffff01),(1,202,0)],[(4,4,233),(1,202,1)]]:
   self.assertFalse(matches_frame(frame))
 def test_no_injection_or_unsupported_device(self):
  with patch.object(backend,'aura_devices',return_value=[]), patch.object(backend,'run') as run:
   with self.assertRaises(ValueError): backend.action(['color','/arbitrary/path','#00ff00'])
   run.assert_not_called()
 def test_reject_unsupported_modes_brightness_and_bad_color(self):
  dev={'path':'/test','brightnessLevels':[0,1], 'modes':[{'value':0}], 'effect':[0,0,[1,2,3],[0,0,0],'Med','Right']}
  with patch.object(backend,'aura_devices',return_value=[dev]),patch.object(backend,'set_property') as write:
   for kind,value in [('color','#ffffff;id'),('mode','99'),('brightness','3')]:
    with self.assertRaises(ValueError): backend.action([kind,'/test',value])
   write.assert_not_called()
 def test_mode_keeps_zone_and_other_effect_fields(self):
  dev={'path':'/test','modes':[{'value':1}], 'effect':[0,0,[1,2,3],[4,5,6],'Med','Right']}
  with patch.object(backend,'aura_devices',return_value=[dev]),patch.object(backend,'set_property') as write:
   backend.action(['mode','/test','1'])
   write.assert_called_once_with('/test','LedModeData','(uu(yyy)(yyy)ss)',1,0,1,2,3,4,5,6,'Med','Right')
 def test_reject_bad_charge_and_profile(self):
  with tempfile.TemporaryDirectory() as tmp:
   bat = Path(tmp)/'BAT0'
   bat.mkdir()
   (bat/'type').write_text('Battery\n')
   (bat/'charge_control_end_threshold').write_text('80\n')
   with patch.object(backend,'status',side_effect=AssertionError('status() should not be called')), \
        patch.object(backend,'profiles',return_value={'profiles':['balanced'],'profile':'balanced'}), \
        patch.object(backend.power_state,'POWER_SUPPLY',Path(tmp)), \
        patch.object(backend,'run') as run:
    with self.assertRaises(ValueError): backend.action(['profile','turbo'])
    with self.assertRaises(ValueError): backend.action(['charge','101'])
    run.assert_not_called()
    backend.action(['profile','balanced'])
    backend.action(['charge','80'])
    self.assertEqual(run.call_args_list[0].args, ('powerprofilesctl','set','balanced'))
    self.assertEqual(run.call_args_list[1].args, ('asusctl','battery','limit','80'))

 def test_charge_requires_available_threshold_without_calling_status(self):
  with tempfile.TemporaryDirectory() as tmp:
   with patch.object(backend,'status',side_effect=AssertionError('status() should not be called')), \
        patch.object(backend.power_state,'POWER_SUPPLY',Path(tmp)), \
        patch.object(backend,'run') as run:
    with self.assertRaisesRegex(ValueError, 'Charge limit unavailable'):
     backend.action(['charge','80'])
    run.assert_not_called()

 def test_install_theme_hook_upgrades_managed_and_refuses_unrelated(self):
  script = Path(backend.__file__).resolve().parent/'scripts'/'90-rog-helper-theme.sh'
  desired = script.read_text()
  with tempfile.TemporaryDirectory() as tmp:
   hook = Path(tmp)/'90-rog-helper-theme.sh'
   with patch.object(backend, 'THEME_HOOK', hook):
    # 1. Missing hook invokes omarchy hook install
    with patch.object(backend, 'run') as run:
     backend.install_theme_hook()
     run.assert_called_once_with('omarchy', 'hook', 'install', 'theme-set', str(script))

    # 2. Managed hook with older body upgrades atomically in place
    hook.write_text('#!/usr/bin/env bash\n# managed-by: rog-helper\necho old\n')
    with patch.object(backend, 'run') as run:
     backend.install_theme_hook()
     run.assert_not_called()
    self.assertEqual(hook.read_text(), desired)
    self.assertEqual(hook.stat().st_mode & 0o777, 0o755)

    # 3. Legacy v0.3.x managed hook upgrades cleanly
    hook.write_text(
        '#!/usr/bin/env bash\n'
        "# Omarchy invokes theme-set hooks after applying the theme's keyboard RGB.\n"
        'backend="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/rog-helper/backend.py"\n'
    )
    with patch.object(backend, 'run') as run:
     backend.install_theme_hook()
     run.assert_not_called()
    self.assertEqual(hook.read_text(), desired)

    # 4. Unrelated user-written hook is refused and preserved
    custom = '#!/usr/bin/env bash\necho custom user hook\n'
    hook.write_text(custom)
    with patch.object(backend, 'run') as run:
     with self.assertRaisesRegex(ValueError, 'different ROG Helper theme hook'):
      backend.install_theme_hook()
     run.assert_not_called()
    self.assertEqual(hook.read_text(), custom)

    # 5. Symlink is refused
    target = Path(tmp)/'other.sh'
    target.write_text(desired)
    hook.unlink()
    hook.symlink_to(target)
    with self.assertRaisesRegex(ValueError, 'different ROG Helper theme hook'):
     backend.install_theme_hook()

 def test_remove_theme_hook_script_safety_and_idempotence(self):
  remover = Path(backend.__file__).resolve().parent/'scripts'/'remove-theme-hook.sh'
  with tempfile.TemporaryDirectory() as tmp:
   env = dict(os.environ, XDG_CONFIG_HOME=tmp)
   hook = Path(tmp)/'omarchy/hooks/theme-set.d/90-rog-helper-theme.sh'
   # Missing hook is idempotent no-op
   self.assertEqual(subprocess.run(['bash', str(remover)], env=env, capture_output=True).returncode, 0)
   # Managed hook is removed
   hook.parent.mkdir(parents=True)
   hook.write_text('#!/usr/bin/env bash\n# managed-by: rog-helper\n')
   self.assertEqual(subprocess.run(['bash', str(remover)], env=env, capture_output=True).returncode, 0)
   self.assertFalse(hook.exists())
   # Unmanaged user hook is refused and preserved
   hook.write_text('#!/usr/bin/env bash\necho keep me\n')
   res = subprocess.run(['bash', str(remover)], env=env, capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertTrue(hook.exists())

 def test_sensors_supports_intel_and_skips_malformed_files(self):
  with tempfile.TemporaryDirectory() as tmp:
   hwmon = Path(tmp)
   intel = hwmon/'hwmon0'
   intel.mkdir()
   (intel/'name').write_text('coretemp\n')
   (intel/'temp1_label').write_text('Package id 0\n')
   (intel/'temp1_input').write_text('51500\n')
   (intel/'temp2_label').write_text('Core 0\n')
   (intel/'temp2_input').write_text('not-a-number\n')
   ec = hwmon/'hwmon1'
   ec.mkdir()
   (ec/'name').write_text('asus-ec-sensors\n')
   (ec/'fan1_label').write_text('cpu_fan\n')
   (ec/'fan1_input').write_text('2400\n')
   ignored = hwmon/'hwmon2'
   ignored.mkdir()
   (ignored/'name').write_text('iwlwifi_1\n')
   (ignored/'temp1_input').write_text('40000\n')
   with patch.object(backend, 'HWMON_DIR', hwmon):
    readings = backend.sensors()
   self.assertEqual(readings, [
       {'label': 'Package id 0', 'value': 51.5, 'unit': '°C'},
       {'label': 'cpu_fan', 'value': 2400, 'unit': 'RPM'},
   ])

 def test_fnlock_hotkey_profile_and_airplane_and_malformed_rfkill(self):
  with tempfile.TemporaryDirectory() as tmp:
   setup_file = Path(tmp)/'setup.json'
   setup_file.write_text('{}')
   with patch.object(backend.fnlock, 'supported', return_value=True), \
        patch.object(backend.fnlock, 'SETUP', setup_file), \
        patch.object(backend.fnlock, 'STATE', Path(tmp)), \
        patch.object(backend.fnlock, 'check_setup'), \
        patch.object(backend.fnlock, 'check_applied'):
    # Profile cycling
    with patch.object(backend, 'profiles', return_value={'profiles': ['power-saver', 'balanced', 'performance'], 'profile': 'balanced'}), \
         patch.object(backend, 'run') as run:
     self.assertEqual(backend.fnlock_hotkey('profile'), 'Power profile: performance')
     run.assert_called_once_with('powerprofilesctl', 'set', 'performance')
    # Airplane toggle block then unblock
    with patch.object(backend, 'run', side_effect=['{"rfkilldevices":[{"soft":"unblocked"}]}', '']) as run:
     self.assertEqual(backend.fnlock_hotkey('airplane'), 'Airplane mode on')
     self.assertEqual(run.call_args_list[1].args, ('rfkill', 'block', 'all'))
    with patch.object(backend, 'run', side_effect=['{"rfkilldevices":[{"soft":"blocked"}]}', '']) as run:
     self.assertEqual(backend.fnlock_hotkey('airplane'), 'Airplane mode off')
     self.assertEqual(run.call_args_list[1].args, ('rfkill', 'unblock', 'all'))
    # Empty or malformed rfkill output raises RuntimeError cleanly
    for bad in ('', '{}', '{"rfkilldevices":[]}', 'not-json'):
     with patch.object(backend, 'run', return_value=bad):
      with self.assertRaises(RuntimeError):
       backend.fnlock_hotkey('airplane')

 def test_notify_preserves_apostrophes_and_escapes_markup(self):
  with patch.object(backend.subprocess, 'run') as run:
   backend.notify("Can't apply <img src=x> & more")
   run.assert_called_once_with(
       ['notify-send', 'ROG Helper', "Can't apply &lt;img src=x&gt; &amp; more"],
       timeout=2, check=False,
   )

 def test_malformed_led_mode_data_is_guarded(self):
  bad_dev = {'path': '/test', 'modes': [{'value': 0}], 'effect': [0, 0]}
  with patch.object(backend, 'aura_devices', return_value=[bad_dev]), \
       patch.object(backend, 'set_property') as write:
   with self.assertRaisesRegex(ValueError, 'Unsupported Aura effect payload'):
    backend.action(['color', '/test', '#112233'])
   write.assert_not_called()
 def test_missing_backends_still_produces_status(self):
  with patch.object(backend,'run',side_effect=FileNotFoundError('missing')),patch.object(backend,'sensors',return_value=[]):
   state=backend.status()
   self.assertEqual(state['devices'],[])
   self.assertEqual(state['power']['profiles'],[])
   self.assertEqual(len(state['errors']),2)

 def test_lightbar_targets_only_rear_bar_and_saves_after_success(self):
  with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
   stack.enter_context(patch.object(backend,'STATE_DIR',Path(tmp)))
   state=Path(tmp)/'lightbar.json'
   stack.enter_context(patch.object(backend,'LIGHTBAR_STATE',state))
   stack.enter_context(patch.object(backend,'z13_binary',return_value='/usr/bin/z13ctl'))
   read = backend.read
   stack.enter_context(patch.object(backend, 'read', side_effect=lambda path, **kwargs:
       'GZ302EA' if str(path).endswith('/product_name') else read(path, **kwargs)))
   run=stack.enter_context(patch.object(backend,'run'))
   backend.action(['color','z13ctl:lightbar','#0000ff'])
   run.assert_called_once_with('/usr/bin/z13ctl','--device','lightbar','apply','--mode','static','--color','0000ff','--brightness','medium')
   self.assertEqual(backend.lightbar_saved()['color'],'#0000ff')
   run.side_effect=RuntimeError('permission denied')
   with self.assertRaises(RuntimeError): backend.action(['color','z13ctl:lightbar','#ff0000'])
   self.assertEqual(backend.lightbar_saved()['color'],'#0000ff')
 def test_lightbar_requires_verified_model_and_backend(self):
  with patch.object(backend,'z13_binary',return_value=None):
   self.assertFalse(backend.lightbar_device()['available'])
   with self.assertRaises(ValueError): backend.action(['color','z13ctl:lightbar','#0000ff'])
  with patch.object(backend,'z13_binary',return_value='/usr/bin/z13ctl'),patch.object(backend,'read',return_value='Other ROG'),patch.object(backend,'run') as run:
   with self.assertRaises(ValueError): backend.action(['color','z13ctl:lightbar','#0000ff'])
   run.assert_not_called()

 def test_keyboard_text_follows_theme_and_manual_color_clears_following(self):
  keyboard = {'path':'/keyboard','name':'Keyboard',
              'effect':[0,0,[255,0,255],[0,0,0],'Med','Right']}
  with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
   root = Path(tmp)
   theme = root/'colors.toml'
   theme.write_text('foreground = "#112233"\n')
   stack.enter_context(patch.multiple(backend, STATE_DIR=root, THEME_COLORS=theme))
   stack.enter_context(patch.object(backend,'aura_devices',return_value=[keyboard]))
   install = stack.enter_context(patch.object(backend,'install_theme_hook'))
   write = stack.enter_context(patch.object(backend,'set_property'))

   backend.action(['keyboard-theme-role','/keyboard','foreground'])
   install.assert_called_once()
   self.assertEqual(backend.keyboard_theme_role(),'foreground')
   theme.write_text('accent = "#7aa2f7"\nforeground = "#a9b1d6"\n')
   # Omarchy has already applied its magenta keyboard override.
   write.reset_mock()
   backend.action(['theme-changed'])
   write.assert_called_once_with('/keyboard','LedModeData','(uu(yyy)(yyy)ss)',
                                0,0,169,177,214,0,0,0,'Med','Right')
   backend.action(['color','/keyboard','#ff00ff'])
   self.assertEqual(backend.keyboard_theme_role(),'')
   write.reset_mock()
   backend.action(['theme-changed'])
   write.assert_not_called()

 def test_udev_scripts_pin_reviewed_rule_bytes_and_hashes(self):
  import hashlib
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  button_bytes = (scripts/'70-rog-helper-button.rules').read_bytes()
  lightbar_bytes = (scripts/'70-rog-helper-lightbar.rules').read_bytes()
  button_sha = hashlib.sha256(button_bytes).hexdigest()
  lightbar_sha = hashlib.sha256(lightbar_bytes).hexdigest()
  button_sub = button_bytes.replace(b'TAG+="uaccess"', b'TAG-="uaccess"')
  lightbar_sub = lightbar_bytes.replace(b'TAG+="uaccess"', b'TAG-="uaccess"')
  button_sub_sha = hashlib.sha256(button_sub).hexdigest()
  lightbar_sub_sha = hashlib.sha256(lightbar_sub).hexdigest()

  install_btn = (scripts/'install-button.sh').read_text()
  install_lb = (scripts/'install-lightbar.sh').read_text()
  revoke = (scripts/'revoke-access.sh').read_text()

  self.assertIn(button_sha, install_btn)
  self.assertIn(button_bytes.decode().strip(), install_btn)
  self.assertIn('mktemp -d /run/rog-helper-udev.XXXXXX', install_btn)
  self.assertNotIn('sudo install', install_btn)

  self.assertIn(lightbar_sha, install_lb)
  self.assertIn(lightbar_bytes.decode().strip(), install_lb)
  self.assertIn('mktemp -d /run/rog-helper-udev.XXXXXX', install_lb)
  self.assertNotIn('sudo install', install_lb)

  self.assertIn(button_sub_sha, revoke)
  self.assertIn(lightbar_sub_sha, revoke)
  self.assertIn(button_sub.decode().strip(), revoke)
  self.assertIn(lightbar_sub.decode().strip(), revoke)
  self.assertIn('mktemp -d /run/rog-helper-udev.XXXXXX', revoke)
  self.assertNotIn('sudo install', revoke)
  self.assertNotIn('$plugin_dir/scripts/$rule_name', revoke)
  self.assertIn("\nelse\n    echo 'Note: setfacl", revoke)
  self.assertNotIn('\nelse:\n    echo', revoke)

 def test_login_lighting_defaults_validation_and_unlock_readback(self):
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_bytes = (scripts/'write-unlock-lighting').read_bytes()
  with tempfile.TemporaryDirectory() as tmp:
   state = Path(tmp)/'state'
   state.mkdir()
   login_cfg = state/'login-lighting.json'
   unlock_cfg = Path(tmp)/'unlock-lighting'
   writer = Path(tmp)/'write-unlock-lighting'
   writer.write_bytes(writer_bytes)
   writer.chmod(0o755)
   login_cfg.write_text('{bad json')
   unlock_cfg.write_text('medium FF7700\n')
   with (mock.patch.object(backend, 'LOGIN_SETTINGS', login_cfg),
         mock.patch.object(backend, 'UNLOCK_LIGHTING_CONFIG', unlock_cfg),
         mock.patch.object(backend, 'UNLOCK_LIGHTING_WRITER', writer),
         mock.patch.object(backend, 'verify_unlock_lighting_writer', side_effect=lambda p=None: backend.verify_unlock_lighting_writer.__wrapped__(p, require_root=False) if hasattr(backend.verify_unlock_lighting_writer, '__wrapped__') else True),
         mock.patch.object(backend, 'keyboard_theme_lock', lambda: contextlib.nullcontext())):
    info = backend.login_lighting()
    self.assertEqual((info['brightness'], info['mode'], info['custom']), ('2', 'desktop', '#ffffff'))
    self.assertTrue(info['unlockHelperInstalled'])
    self.assertEqual(info['unlockApplied'], {'brightness': '2', 'color': '#ff7700'})

    msg = backend.action(['login-setting', 'custom', '#FF7700'])
    self.assertIn('Apply at disk unlock', msg)
    self.assertEqual(json.loads(login_cfg.read_text())['custom'], '#ff7700')

    with self.assertRaises(ValueError):
     backend.action(['login-setting', 'brightness', '9'])
    with self.assertRaises(ValueError):
     backend.action(['login-setting', 'custom', 'not-a-color'])

 def test_login_sync_unlock_passes_validated_args_and_handles_missing_helper(self):
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_bytes = (scripts/'write-unlock-lighting').read_bytes()
  real_verify = backend.verify_unlock_lighting_writer
  with tempfile.TemporaryDirectory() as tmp:
   login_cfg = Path(tmp)/'login-lighting.json'
   login_cfg.write_text(json.dumps({'brightness': '2', 'mode': 'custom', 'custom': '#ff7700'}))
   writer = Path(tmp)/'rog-helper-write-unlock-lighting'
   calls = []
   def fake_run(cmd, **kwargs):
    calls.append(cmd)
    return mock.Mock(returncode=0, stdout='', stderr='')
   with (mock.patch.object(backend, 'LOGIN_SETTINGS', login_cfg),
         mock.patch.object(backend, 'UNLOCK_LIGHTING_WRITER', writer),
         mock.patch.object(backend, 'verify_unlock_lighting_writer', side_effect=lambda p=None: real_verify(p, require_root=False)),
         mock.patch.object(backend, 'keyboard_theme_lock', lambda: contextlib.nullcontext()),
         mock.patch.object(backend.subprocess, 'run', side_effect=fake_run)):
    with self.assertRaises(RuntimeError):
     backend.action(['login-sync-unlock'])
    # Tampered helper is rejected before pkexec.
    writer.write_text('#!/bin/bash\necho tampered\n')
    writer.chmod(0o755)
    with self.assertRaises(RuntimeError):
     backend.action(['login-sync-unlock'])
    self.assertEqual(calls, [])
    # Exact reviewed helper passes verification and runs via pkexec.
    writer.write_bytes(writer_bytes)
    writer.chmod(0o755)
    result = backend.action(['login-sync-unlock'])
    self.assertIn('next startup', result)
    self.assertEqual(calls[-1], ['/usr/bin/pkexec', str(writer), 'medium', 'ff7700'])

 def test_verify_unlock_lighting_writer_rejects_tampered_symlink_writable_and_non_root(self):
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_bytes = (scripts/'write-unlock-lighting').read_bytes()
  with tempfile.TemporaryDirectory() as tmp:
   valid = Path(tmp)/'valid'
   valid.write_bytes(writer_bytes)
   valid.chmod(0o755)
   self.assertTrue(backend.verify_unlock_lighting_writer(valid, require_root=False))
   if os.geteuid() != 0:
    self.assertFalse(backend.verify_unlock_lighting_writer(valid, require_root=True))
   link = Path(tmp)/'link'
   link.symlink_to(valid)
   self.assertFalse(backend.verify_unlock_lighting_writer(link, require_root=False))
   valid.chmod(0o775)
   self.assertFalse(backend.verify_unlock_lighting_writer(valid, require_root=False))
   valid.chmod(0o755)
   tampered = Path(tmp)/'tampered'
   tampered.write_bytes(writer_bytes + b'\n')
   tampered.chmod(0o755)
   self.assertFalse(backend.verify_unlock_lighting_writer(tampered, require_root=False))

 def test_unlock_lighting_scripts_pin_reviewed_bytes_and_root_staging(self):
  import hashlib, re
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_bytes = (scripts/'write-unlock-lighting').read_bytes()
  writer_sha = hashlib.sha256(writer_bytes).hexdigest()
  installer = (scripts/'install-unlock-lighting.sh').read_text()

  self.assertEqual(backend.UNLOCK_LIGHTING_WRITER_SHA256, writer_sha)
  self.assertIn(writer_sha, installer)
  self.assertIn('mktemp -d /run/rog-helper-unlock.XXXXXX', installer)
  self.assertNotIn('sudo install', installer)
  self.assertIn(writer_bytes.decode().strip(), installer)

  for var, tag in [('expected_writer_sha256', 'WRITER'),
                   ('expected_hook_sha256', 'HOOK'),
                   ('expected_install_sha256', 'INSTALL'),
                   ('expected_conf_sha256', 'CONF')]:
   m_sha = re.search(rf'{var}="([0-9a-f]{{64}})"', installer)
   m_body = re.search(rf"cat > \"\$root_tmp/[^\"]+\" <<'{tag}'\n(.*?)\n{tag}\n", installer, re.S)
   self.assertIsNotNone(m_sha, f'missing {var}')
   self.assertIsNotNone(m_body, f'missing {tag} heredoc')
   self.assertEqual(hashlib.sha256((m_body.group(1) + '\n').encode()).hexdigest(), m_sha.group(1))

 def test_write_unlock_lighting_rolls_back_on_rebuild_failure(self):
  import subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  raw = (scripts/'write-unlock-lighting').read_text()
  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   etc_dir = root/'etc-rog-helper'
   run_dir = root/'run'
   boot_dir = root/'boot'
   efi_boot = root/'efi-boot'
   store = root/'var/lib/omarchy/boot'
   for sub in (run_dir, boot_dir/'EFI/Linux', efi_boot/'EFI/Linux', efi_boot/'loader/entries',
               store/'images/linux-omarchy-prev11111111', store/'current', store/'published', store/'tmp'):
    sub.mkdir(parents=True, exist_ok=True)
   prev_img_dir = store/'images/linux-omarchy-prev11111111'
   (prev_img_dir/'vmlinuz').write_bytes(b'prior-vmlinuz')
   (prev_img_dir/'initramfs.img').write_bytes(b'prior-store-initramfs')
   (prev_img_dir/'manifest').write_text('PKGBASE=linux-omarchy\n')
   cur_link = store/'current/linux-omarchy'
   cur_link.symlink_to('../images/linux-omarchy-prev11111111')
   prev_key = store/'published/omarchy-deadbeef-linux-omarchy-prev11111111.efi.key'
   prev_key.write_text('prior-key\n')
   prev_uki = efi_boot/'EFI/Linux/omarchy-deadbeef-linux-omarchy-prev11111111.efi'
   prev_uki.write_bytes(b'prior-efi-uki')
   prev_conf = efi_boot/'loader/entries/omarchy-deadbeef-linux-omarchy-prev11111111.conf'
   prev_conf.write_text('title Omarchy\n')

   parts_bin = root/'boot-partitions'
   parts_bin.write_text(f'#!/bin/bash\nprintf "%s\\t%s\\n" "{efi_boot}" "{efi_boot}"\n')
   parts_bin.chmod(0o755)
   fail_sync = root/'fail-sync'
   fail_sync.write_text('#!/bin/bash\nexit 1\n')
   fail_sync.chmod(0o755)
   # Simulate import updating /var/lib/omarchy/boot/current + partial ESP write before sync fails.
   fail_bin = root/'fail-rebuild'
   fail_bin.write_text(
    '#!/bin/bash\n'
    f'mkdir -p "{store}/images/linux-omarchy-broken222222"\n'
    f'printf "broken-initramfs" > "{store}/images/linux-omarchy-broken222222/initramfs.img"\n'
    f'ln -sfn "../images/linux-omarchy-broken222222" "{cur_link}"\n'
    f'printf "mutated" > "{prev_img_dir}/initramfs.img"\n'
    f'printf "broken-key\\n" > "{store}/published/omarchy-deadbeef-linux-omarchy-broken222222.efi.key"\n'
    f'printf "partial-uki" > "{efi_boot}/EFI/Linux/omarchy-deadbeef-linux-omarchy-broken222222.efi.new"\n'
    f'printf "corrupted-uki" > "{prev_uki}"\n'
    'exit 1\n'
   )
   fail_bin.chmod(0o755)
   ok_bin = root/'ok-rebuild'
   ok_bin.write_text('#!/bin/bash\nexit 0\n')
   ok_bin.chmod(0o755)

   def rewrite(script_text, rebuild_bin):
    for orig, repl in [
     ('dir=/etc/rog-helper', f'dir={etc_dir}'),
     ('boot_store=/var/lib/omarchy/boot', f'boot_store={store}'),
     ('/run/rog-helper-write.XXXXXX', f'{run_dir}/rog-helper-write.XXXXXX'),
     ('boot_roots=(/boot)', f'boot_roots=({boot_dir})'),
     ('/usr/bin/omarchy-boot-partitions', str(parts_bin)),
     ('/usr/bin/omarchy-boot-sync', str(fail_sync)),
     ('/usr/bin/omarchy-boot-rebuild', str(rebuild_bin)),
    ]:
     script_text = script_text.replace(orig, repl)
    return script_text

   failing = root/'writer-fail'
   failing.write_text(rewrite(raw, fail_bin))
   failing.chmod(0o755)

   # 1) Absent prior config: failure removes config dir and restores boot store + ESP artifacts even when sync fails.
   res = subprocess.run([str(failing), 'medium', 'ff7700'], capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertFalse(etc_dir.exists())
   self.assertEqual(os.readlink(cur_link), '../images/linux-omarchy-prev11111111')
   self.assertEqual((prev_img_dir/'initramfs.img').read_bytes(), b'prior-store-initramfs')
   self.assertFalse((store/'images/linux-omarchy-broken222222').exists())
   self.assertFalse((store/'published/omarchy-deadbeef-linux-omarchy-broken222222.efi.key').exists())
   self.assertEqual(prev_key.read_text(), 'prior-key\n')
   self.assertEqual(prev_uki.read_bytes(), b'prior-efi-uki')
   self.assertFalse((efi_boot/'EFI/Linux/omarchy-deadbeef-linux-omarchy-broken222222.efi.new').exists())
   self.assertEqual(list((store/'tmp').iterdir()), [])

   # 2) Existing prior config: failure restores exact previous contents and boot store.
   etc_dir.mkdir(mode=0o755)
   cfg = etc_dir/'unlock-lighting'
   cfg.write_text('high logo\n')
   res = subprocess.run([str(failing), 'low', '112233'], capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertEqual(cfg.read_text(), 'high logo\n')
   self.assertEqual([p.name for p in etc_dir.iterdir()], ['unlock-lighting'])
   self.assertEqual(os.readlink(cur_link), '../images/linux-omarchy-prev11111111')

   # 3) Success writes new config and leaves no temp/backup files.
   passing = root/'writer-ok'
   passing.write_text(rewrite(raw, ok_bin))
   passing.chmod(0o755)
   res = subprocess.run([str(passing), 'low', '112233'], capture_output=True, text=True)
   self.assertEqual(res.returncode, 0, res.stderr)
   self.assertEqual(cfg.read_text(), 'low 112233\n')
   self.assertEqual([p.name for p in etc_dir.iterdir()], ['unlock-lighting'])
   self.assertEqual(list((store/'tmp').iterdir()), [])
   self.assertEqual(list(run_dir.iterdir()), [])

 def test_write_unlock_lighting_retains_recovery_data_when_restore_fails(self):
  import subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  raw = (scripts/'write-unlock-lighting').read_text()
  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   etc_dir = root/'etc-rog-helper'
   run_dir = root/'run'
   boot_dir = root/'boot'
   efi_boot = root/'efi-boot'
   store = root/'var/lib/omarchy/boot'
   for sub in (etc_dir, run_dir, boot_dir/'EFI/Linux', efi_boot/'EFI/Linux', efi_boot/'loader/entries',
               store/'images/linux-omarchy-prev11111111', store/'current', store/'published', store/'tmp'):
    sub.mkdir(parents=True, exist_ok=True)
   (etc_dir/'unlock-lighting').write_text('high logo\n')
   prev_img_dir = store/'images/linux-omarchy-prev11111111'
   (prev_img_dir/'vmlinuz').write_bytes(b'prior-vmlinuz')
   (prev_img_dir/'initramfs.img').write_bytes(b'prior-store-initramfs')
   (prev_img_dir/'manifest').write_text('PKGBASE=linux-omarchy\n')
   cur_link = store/'current/linux-omarchy'
   cur_link.symlink_to('../images/linux-omarchy-prev11111111')
   prev_uki = efi_boot/'EFI/Linux/omarchy-deadbeef-linux-omarchy-prev11111111.efi'
   prev_uki.write_bytes(b'prior-efi-uki')

   parts_bin = root/'boot-partitions'
   parts_bin.write_text(f'#!/bin/bash\nprintf "%s\\t%s\\n" "{efi_boot}" "{efi_boot}"\n')
   parts_bin.chmod(0o755)
   fail_sync = root/'fail-sync'
   fail_sync.write_text('#!/bin/bash\nexit 1\n')
   fail_sync.chmod(0o755)
   # Simulate rebuild removing prior image, flipping current to new image, then images/ becoming unwritable.
   fail_bin = root/'fail-rebuild'
   fail_bin.write_text(
    '#!/bin/bash\n'
    f'mkdir -p "{store}/images/linux-omarchy-failed999999"\n'
    f'printf "failed-initramfs" > "{store}/images/linux-omarchy-failed999999/initramfs.img"\n'
    f'ln -sfn "../images/linux-omarchy-failed999999" "{cur_link}"\n'
    f'rm -rf "{prev_img_dir}"\n'
    f'chmod 0555 "{store}/images"\n'
    'exit 1\n'
   )
   fail_bin.chmod(0o755)

   script_text = raw
   for orig, repl in [
    ('dir=/etc/rog-helper', f'dir={etc_dir}'),
    ('boot_store=/var/lib/omarchy/boot', f'boot_store={store}'),
    ('/run/rog-helper-write.XXXXXX', f'{run_dir}/rog-helper-write.XXXXXX'),
    ('boot_roots=(/boot)', f'boot_roots=({boot_dir})'),
    ('/usr/bin/omarchy-boot-partitions', str(parts_bin)),
    ('/usr/bin/omarchy-boot-sync', str(fail_sync)),
    ('/usr/bin/omarchy-boot-rebuild', str(fail_bin)),
   ]:
    script_text = script_text.replace(orig, repl)
   failing = root/'writer-fail'
   failing.write_text(script_text)
   failing.chmod(0o755)

   try:
    res = subprocess.run([str(failing), 'low', '112233'], capture_output=True, text=True)
    self.assertNotEqual(res.returncode, 0)
    self.assertIn('rollback verification incomplete; retaining recovery data', res.stderr)
    # Current boot entry must NOT be pointed at the missing prior image directory.
    self.assertEqual(os.readlink(cur_link), '../images/linux-omarchy-failed999999')
    self.assertTrue(cur_link.is_dir())
    self.assertTrue((store/'images/linux-omarchy-failed999999/initramfs.img').is_file())
    # Recovery copies in /var/lib/omarchy/boot/tmp and /run must be retained.
    bak_dirs = list((store/'tmp').glob('rog-helper-bak.*'))
    self.assertEqual(len(bak_dirs), 1)
    self.assertEqual((bak_dirs[0]/'prev-image/initramfs.img').read_bytes(), b'prior-store-initramfs')
    self.assertTrue((bak_dirs[0]/'boot-backup/store-prev-image.sha256').is_file())
    run_dirs = list(run_dir.glob('rog-helper-write.*'))
    self.assertEqual(len(run_dirs), 1)
   finally:
    (store/'images').chmod(0o755)

 def test_install_unlock_lighting_rolls_back_on_rebuild_failure(self):
  import re, subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  installer = (scripts/'install-unlock-lighting.sh').read_text()
  self.assertNotIn('"$USER"', installer)
  self.assertNotIn('"$HOME"', installer)
  self.assertNotIn('"$installed_dir" <<', installer)
  m_block = re.search(r"<<'ROOT_INSTALL'\n(.*?)\nROOT_INSTALL\n", installer, re.S)
  self.assertIsNotNone(m_block)
  shas = {k: re.search(rf'{k}="([0-9a-f]{{64}})"', installer).group(1)
          for k in ('expected_writer_sha256', 'expected_hook_sha256', 'expected_install_sha256', 'expected_conf_sha256')}

  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   efi_boot = root/'efi-boot'
   store = root/'var/lib/omarchy/boot'
   for sub in ('run', 'boot/EFI/Linux', 'efi-boot/EFI/Linux', 'efi-boot/loader/entries',
               'var/lib/omarchy/boot/images/linux-omarchy-prev11111111',
               'var/lib/omarchy/boot/current', 'var/lib/omarchy/boot/published', 'var/lib/omarchy/boot/tmp',
               'usr/local/libexec', 'etc/initcpio/hooks', 'etc/initcpio/install', 'etc/mkinitcpio.conf.d', 'etc/systemd/system'):
    (root/sub).mkdir(parents=True, exist_ok=True)
   # Pre-existing config, boot-store image, and /boot + XBOOTLDR artifacts.
   (root/'etc/rog-helper').mkdir(parents=True)
   prior_cfg = root/'etc/rog-helper/unlock-lighting'
   prior_cfg.write_text('off logo\n')
   prior_img = root/'boot/initramfs-linux-omarchy.img'
   prior_img.write_bytes(b'prior-working-initramfs')
   prior_uki = efi_boot/'EFI/Linux/omarchy-deadbeef-linux-omarchy-prev11111111.efi'
   prior_uki.write_bytes(b'prior-working-uki')
   prior_conf = efi_boot/'loader/entries/omarchy-deadbeef-linux-omarchy-prev11111111.conf'
   prior_conf.write_text('title Omarchy Prior\n')
   prev_img_dir = store/'images/linux-omarchy-prev11111111'
   (prev_img_dir/'vmlinuz').write_bytes(b'prior-vmlinuz')
   (prev_img_dir/'initramfs.img').write_bytes(b'prior-store-initramfs')
   (prev_img_dir/'manifest').write_text('PKGBASE=linux-omarchy\n')
   cur_link = store/'current/linux-omarchy'
   cur_link.symlink_to('../images/linux-omarchy-prev11111111')
   prev_key = store/'published/omarchy-deadbeef-linux-omarchy-prev11111111.efi.key'
   prev_key.write_text('prior-key\n')

   parts_bin = root/'boot-partitions'
   parts_bin.write_text(f'#!/bin/bash\nprintf "%s\\t%s\\n" "{efi_boot}" "{efi_boot}"\n')
   parts_bin.chmod(0o755)
   fail_sync = root/'fail-sync'
   fail_sync.write_text('#!/bin/bash\nexit 1\n')
   fail_sync.chmod(0o755)
   # Simulate omarchy-boot-rebuild importing a new image into /var/lib/omarchy/boot,
   # pruning the prior image dir, mutating /boot & ESP UKIs, and then failing sync.
   fail_bin = root/'fail-rebuild'
   fail_bin.write_text(
    '#!/bin/bash\n'
    f'touch "{root}/rebuild-ran"\n'
    f'mkdir -p "{store}/images/linux-omarchy-failed999999"\n'
    f'printf "failed-initramfs" > "{store}/images/linux-omarchy-failed999999/initramfs.img"\n'
    f'ln -sfn "../images/linux-omarchy-failed999999" "{cur_link}"\n'
    f'rm -rf "{prev_img_dir}"\n'
    f'printf "new-key\\n" > "{store}/published/omarchy-deadbeef-linux-omarchy-failed999999.efi.key"\n'
    f'printf "mutated-initramfs" > "{prior_img}"\n'
    f'printf "unexpected-new-img" > "{root}/boot/initramfs-linux-omarchy-extra.img"\n'
    f'printf "corrupted-uki" > "{prior_uki}"\n'
    f'printf "partial-uki" > "{efi_boot}/EFI/Linux/omarchy-deadbeef-linux-omarchy-failed999999.efi"\n'
    'exit 1\n'
   )
   fail_bin.chmod(0o755)

   raw_block = m_block.group(1)
   preserved = {}
   sandbox_script = raw_block
   for tag in ('WRITER', 'HOOK', 'INSTALL', 'CONF'):
    m_doc = re.search(rf"(cat > \"\$root_tmp/[^\"]+\" <<'{tag}'\n.*?\n{tag}\n)", sandbox_script, re.S)
    self.assertIsNotNone(m_doc, f'missing {tag}')
    tok = f'__ROG_HELPER_PRESERVED_{tag}__'
    preserved[tok] = m_doc.group(1)
    sandbox_script = sandbox_script.replace(m_doc.group(1), tok, 1)
   for orig, repl in [
    ('boot_store=/var/lib/omarchy/boot', f'boot_store={store}'),
    ('/run/rog-helper-unlock.XXXXXX', f'{root}/run/rog-helper-unlock.XXXXXX'),
    ('boot_roots=(/boot)', f'boot_roots=({root}/boot)'),
    ('/usr/local/libexec', f'{root}/usr/local/libexec'),
    ('/etc/initcpio', f'{root}/etc/initcpio'),
    ('/etc/mkinitcpio.conf.d', f'{root}/etc/mkinitcpio.conf.d'),
    ('/etc/rog-helper', f'{root}/etc/rog-helper'),
    ('/etc/systemd/system', f'{root}/etc/systemd/system'),
    ('/usr/bin/omarchy-boot-partitions', str(parts_bin)),
    ('/usr/bin/omarchy-boot-sync', str(fail_sync)),
    ('/usr/bin/omarchy-boot-rebuild', str(fail_bin)),
   ]:
    sandbox_script = sandbox_script.replace(orig, repl)
   for tok, body in preserved.items():
    sandbox_script = sandbox_script.replace(tok, body, 1)

   res = subprocess.run(
    ['bash', '-euo', 'pipefail', '-s', '--',
     shas['expected_writer_sha256'], shas['expected_hook_sha256'],
     shas['expected_install_sha256'], shas['expected_conf_sha256']],
    input=sandbox_script, capture_output=True, text=True,
   )
   self.assertNotEqual(res.returncode, 0)
   self.assertTrue((root/'rebuild-ran').is_file(), res.stderr)
   # Newly installed files are all removed on rollback.
   self.assertFalse((root/'usr/local/libexec/rog-helper-write-unlock-lighting').exists())
   self.assertFalse((root/'etc/initcpio/hooks/rog-z13-keyboard').exists())
   self.assertFalse((root/'etc/initcpio/install/rog-z13-keyboard').exists())
   self.assertFalse((root/'etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf').exists())
   # Pre-existing config, /var/lib/omarchy/boot store, /boot, and XBOOTLDR artifacts are restored even when sync fails.
   self.assertEqual(prior_cfg.read_text(), 'off logo\n')
   self.assertEqual(os.readlink(cur_link), '../images/linux-omarchy-prev11111111')
   self.assertEqual((prev_img_dir/'initramfs.img').read_bytes(), b'prior-store-initramfs')
   self.assertEqual((prev_img_dir/'vmlinuz').read_bytes(), b'prior-vmlinuz')
   self.assertFalse((store/'images/linux-omarchy-failed999999').exists())
   self.assertFalse((store/'published/omarchy-deadbeef-linux-omarchy-failed999999.efi.key').exists())
   self.assertEqual(prev_key.read_text(), 'prior-key\n')
   self.assertEqual(prior_img.read_bytes(), b'prior-working-initramfs')
   self.assertEqual(prior_uki.read_bytes(), b'prior-working-uki')
   self.assertEqual(prior_conf.read_text(), 'title Omarchy Prior\n')
   self.assertFalse((root/'boot/initramfs-linux-omarchy-extra.img').exists())
   self.assertFalse((efi_boot/'EFI/Linux/omarchy-deadbeef-linux-omarchy-failed999999.efi').exists())
   self.assertEqual(list((store/'tmp').iterdir()), [])
   self.assertEqual(list((root/'run').iterdir()), [])

 def test_install_unlock_lighting_retains_recovery_data_when_restore_fails(self):
  import re, subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  installer = (scripts/'install-unlock-lighting.sh').read_text()
  m_block = re.search(r"<<'ROOT_INSTALL'\n(.*?)\nROOT_INSTALL\n", installer, re.S)
  self.assertIsNotNone(m_block)
  shas = {k: re.search(rf'{k}="([0-9a-f]{{64}})"', installer).group(1)
          for k in ('expected_writer_sha256', 'expected_hook_sha256', 'expected_install_sha256', 'expected_conf_sha256')}

  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   efi_boot = root/'efi-boot'
   store = root/'var/lib/omarchy/boot'
   for sub in ('run', 'boot/EFI/Linux', 'efi-boot/EFI/Linux', 'efi-boot/loader/entries',
               'var/lib/omarchy/boot/images/linux-omarchy-prev11111111',
               'var/lib/omarchy/boot/current', 'var/lib/omarchy/boot/published', 'var/lib/omarchy/boot/tmp',
               'usr/local/libexec', 'etc/initcpio/hooks', 'etc/initcpio/install', 'etc/mkinitcpio.conf.d', 'etc/systemd/system'):
    (root/sub).mkdir(parents=True, exist_ok=True)
   (root/'etc/rog-helper').mkdir(parents=True)
   prior_cfg = root/'etc/rog-helper/unlock-lighting'
   prior_cfg.write_text('off logo\n')
   prev_img_dir = store/'images/linux-omarchy-prev11111111'
   (prev_img_dir/'vmlinuz').write_bytes(b'prior-vmlinuz')
   (prev_img_dir/'initramfs.img').write_bytes(b'prior-store-initramfs')
   (prev_img_dir/'manifest').write_text('PKGBASE=linux-omarchy\n')
   cur_link = store/'current/linux-omarchy'
   cur_link.symlink_to('../images/linux-omarchy-prev11111111')
   prior_uki = efi_boot/'EFI/Linux/omarchy-deadbeef-linux-omarchy-prev11111111.efi'
   prior_uki.write_bytes(b'prior-working-uki')

   parts_bin = root/'boot-partitions'
   parts_bin.write_text(f'#!/bin/bash\nprintf "%s\\t%s\\n" "{efi_boot}" "{efi_boot}"\n')
   parts_bin.chmod(0o755)
   fail_sync = root/'fail-sync'
   fail_sync.write_text('#!/bin/bash\nexit 1\n')
   fail_sync.chmod(0o755)
   fail_bin = root/'fail-rebuild'
   fail_bin.write_text(
    '#!/bin/bash\n'
    f'touch "{root}/rebuild-ran"\n'
    f'mkdir -p "{store}/images/linux-omarchy-failed999999"\n'
    f'printf "failed-initramfs" > "{store}/images/linux-omarchy-failed999999/initramfs.img"\n'
    f'ln -sfn "../images/linux-omarchy-failed999999" "{cur_link}"\n'
    f'rm -rf "{prev_img_dir}"\n'
    f'chmod 0555 "{store}/images"\n'
    'exit 1\n'
   )
   fail_bin.chmod(0o755)

   raw_block = m_block.group(1)
   preserved = {}
   sandbox_script = raw_block
   for tag in ('WRITER', 'HOOK', 'INSTALL', 'CONF'):
    m_doc = re.search(rf"(cat > \"\$root_tmp/[^\"]+\" <<'{tag}'\n.*?\n{tag}\n)", sandbox_script, re.S)
    self.assertIsNotNone(m_doc, f'missing {tag}')
    tok = f'__ROG_HELPER_PRESERVED_{tag}__'
    preserved[tok] = m_doc.group(1)
    sandbox_script = sandbox_script.replace(m_doc.group(1), tok, 1)
   for orig, repl in [
    ('boot_store=/var/lib/omarchy/boot', f'boot_store={store}'),
    ('/run/rog-helper-unlock.XXXXXX', f'{root}/run/rog-helper-unlock.XXXXXX'),
    ('boot_roots=(/boot)', f'boot_roots=({root}/boot)'),
    ('/usr/local/libexec', f'{root}/usr/local/libexec'),
    ('/etc/initcpio', f'{root}/etc/initcpio'),
    ('/etc/mkinitcpio.conf.d', f'{root}/etc/mkinitcpio.conf.d'),
    ('/etc/rog-helper', f'{root}/etc/rog-helper'),
    ('/etc/systemd/system', f'{root}/etc/systemd/system'),
    ('/usr/bin/omarchy-boot-partitions', str(parts_bin)),
    ('/usr/bin/omarchy-boot-sync', str(fail_sync)),
    ('/usr/bin/omarchy-boot-rebuild', str(fail_bin)),
   ]:
    sandbox_script = sandbox_script.replace(orig, repl)
   for tok, body in preserved.items():
    sandbox_script = sandbox_script.replace(tok, body, 1)

   try:
    res = subprocess.run(
     ['bash', '-euo', 'pipefail', '-s', '--',
      shas['expected_writer_sha256'], shas['expected_hook_sha256'],
      shas['expected_install_sha256'], shas['expected_conf_sha256']],
     input=sandbox_script, capture_output=True, text=True,
    )
    self.assertNotEqual(res.returncode, 0)
    self.assertTrue((root/'rebuild-ran').is_file(), res.stderr)
    self.assertIn('rollback verification incomplete; retaining recovery data', res.stderr)
    self.assertEqual(prior_cfg.read_text(), 'off logo\n')
    self.assertEqual(os.readlink(cur_link), '../images/linux-omarchy-failed999999')
    self.assertTrue(cur_link.is_dir())
    self.assertTrue((store/'images/linux-omarchy-failed999999/initramfs.img').is_file())
    bak_dirs = list((store/'tmp').glob('rog-helper-bak.*'))
    self.assertEqual(len(bak_dirs), 1)
    self.assertEqual((bak_dirs[0]/'prev-image/initramfs.img').read_bytes(), b'prior-store-initramfs')
    self.assertTrue((bak_dirs[0]/'boot-backup/store-prev-image.sha256').is_file())
    run_dirs = list((root/'run').glob('rog-helper-unlock.*'))
    self.assertEqual(len(run_dirs), 1)
   finally:
    (store/'images').chmod(0o755)

 def test_install_unlock_lighting_derives_sudo_user_and_encodes_dropin(self):
  import pwd, re, subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  installer = (scripts/'install-unlock-lighting.sh').read_text()
  m_gen = re.search(r"<<'DROPIN_GEN'\n(.*?)\nDROPIN_GEN\n", installer, re.S)
  self.assertIsNotNone(m_gen)
  gen_code = m_gen.group(1)

  with tempfile.TemporaryDirectory() as tmp:
   out = Path(tmp)/'10-rog-helper.conf'
   # Missing or root SUDO_USER must be rejected.
   for bad_user in ('', 'root', 'bad user', 'evil\nExecStart=/bin/sh'):
    env = {'PATH': os.environ.get('PATH', ''), 'SUDO_USER': bad_user}
    res = subprocess.run(['python3', '-B', '-', str(out)], input=gen_code, env=env, capture_output=True, text=True)
    self.assertNotEqual(res.returncode, 0)
    self.assertFalse(out.exists())

   # Valid SUDO_USER with special characters in home path encodes % and quotes safely.
   special_home = Path(tmp)/'user 100% "home"'
   plugin_dir = special_home/'.config/omarchy/plugins/rog-helper'
   plugin_dir.mkdir(parents=True)
   (plugin_dir/'backend.py').write_text('# stub\n')
   uid = os.geteuid()
   harness = (
    'import pwd, types\n'
    f'pwd.getpwnam = lambda u: types.SimpleNamespace(pw_name=u, pw_uid={uid}, pw_dir={str(special_home)!r})\n'
    + gen_code
   )
   env = {'PATH': os.environ.get('PATH', ''), 'SUDO_USER': 'alice', 'SUDO_UID': str(uid), 'HOME': '/attacker/ignored'}
   res = subprocess.run(['python3', '-B', '-', str(out)], input=harness, env=env, capture_output=True, text=True)
   self.assertEqual(res.returncode, 0, res.stderr)
   content = out.read_text()
   self.assertIn('User=alice\n', content)
   self.assertNotIn('/attacker/ignored', content)
   self.assertIn('100%% \\"home\\"', content)
   self.assertIn('Environment="HOME=', content)
   self.assertIn('ExecStart=/usr/bin/python3 -B "', content)

 def test_unlock_lighting_initial_backup_failure_preserves_live_config(self):
  import re, subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_raw = (scripts/'write-unlock-lighting').read_text()
  installer = (scripts/'install-unlock-lighting.sh').read_text()
  remover = (scripts/'remove-unlock-lighting.sh').read_text()
  m_inst = re.search(r"<<'ROOT_INSTALL'\n(.*?)\nROOT_INSTALL\n", installer, re.S)
  m_rem = re.search(r"<<'ROOT_REMOVE'\n(.*?)\nROOT_REMOVE\n", remover, re.S)
  self.assertIsNotNone(m_inst)
  self.assertIsNotNone(m_rem)
  shas = {k: re.search(rf'{k}="([0-9a-f]{{64}})"', installer).group(1)
          for k in ('expected_writer_sha256', 'expected_hook_sha256', 'expected_install_sha256', 'expected_conf_sha256')}

  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   fake_bin = root/'fake-bin'
   fake_bin.mkdir()
   real_cp = subprocess.check_output(['which', 'cp'], text=True).strip()
   # Fail cp when copying unlock-lighting into backup directory.
   cp_wrap = fake_bin/'cp'
   cp_wrap.write_text(
    '#!/bin/bash\n'
    'for a in "$@"; do\n'
    '  case "$a" in *config.bak|*unlock-lighting.data) exit 1 ;; esac\n'
    'done\n'
    f'exec "{real_cp}" "$@"\n'
   )
   cp_wrap.chmod(0o755)
   env = dict(os.environ, PATH=f'{fake_bin}:{os.environ.get("PATH", "")}')

   for sub in ('run', 'boot', 'etc/rog-helper', 'usr/local/libexec', 'etc/initcpio/hooks', 'etc/initcpio/install', 'etc/mkinitcpio.conf.d', 'etc/systemd/system'):
    (root/sub).mkdir(parents=True, exist_ok=True)
   live_cfg = root/'etc/rog-helper/unlock-lighting'
   live_cfg.write_text('high ff00aa\n')
   live_cfg.chmod(0o644)

   # 1) write-unlock-lighting must leave live config untouched when initial backup fails.
   w = root/'writer'
   w.write_text(
    writer_raw
    .replace('dir=/etc/rog-helper', f'dir={root}/etc/rog-helper')
    .replace('boot_store=/var/lib/omarchy/boot', f'boot_store={root}/var/lib/omarchy/boot')
    .replace('/run/rog-helper-write.XXXXXX', f'{root}/run/rog-helper-write.XXXXXX')
    .replace('boot_roots=(/boot)', f'boot_roots=({root}/boot)')
    .replace('/usr/bin/omarchy-boot-partitions', f'{root}/missing-partitions')
    .replace('/usr/bin/omarchy-boot-rebuild', f'{root}/missing-rebuild')
   )
   w.chmod(0o755)
   res = subprocess.run([str(w), 'low', '112233'], env=env, capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertTrue(live_cfg.is_file())
   self.assertEqual(live_cfg.read_text(), 'high ff00aa\n')

   # 2) install-unlock-lighting.sh must leave live config untouched when initial backup fails.
   inst_script = m_inst.group(1)
   for orig, repl in [
    ('/run/rog-helper-unlock.XXXXXX', f'{root}/run/rog-helper-unlock.XXXXXX'),
    ('boot_store=/var/lib/omarchy/boot', f'boot_store={root}/var/lib/omarchy/boot'),
    ('boot_roots=(/boot)', f'boot_roots=({root}/boot)'),
    ('/usr/bin/omarchy-boot-partitions', f'{root}/missing-partitions'),
    ('/usr/local/libexec', f'{root}/usr/local/libexec'),
    ('/etc/initcpio', f'{root}/etc/initcpio'),
    ('/etc/mkinitcpio.conf.d', f'{root}/etc/mkinitcpio.conf.d'),
    ('/etc/rog-helper', f'{root}/etc/rog-helper'),
    ('/etc/systemd/system', f'{root}/etc/systemd/system'),
    ('/usr/bin/omarchy-boot-rebuild', f'{root}/missing-rebuild'),
   ]:
    inst_script = inst_script.replace(orig, repl)
   res = subprocess.run(
    ['bash', '-euo', 'pipefail', '-s', '--',
     shas['expected_writer_sha256'], shas['expected_hook_sha256'],
     shas['expected_install_sha256'], shas['expected_conf_sha256']],
    input=inst_script, env=env, capture_output=True, text=True,
   )
   self.assertNotEqual(res.returncode, 0)
   self.assertTrue(live_cfg.is_file())
   self.assertEqual(live_cfg.read_text(), 'high ff00aa\n')

   # 3) remove-unlock-lighting.sh must leave live config untouched when initial backup fails.
   rem_script = m_rem.group(1)
   for orig, repl in [
    ('/run/rog-helper-remove.XXXXXX', f'{root}/run/rog-helper-remove.XXXXXX'),
    ('boot_store=/var/lib/omarchy/boot', f'boot_store={root}/var/lib/omarchy/boot'),
    ('boot_roots=(/boot)', f'boot_roots=({root}/boot)'),
    ('/usr/bin/omarchy-boot-partitions', f'{root}/missing-partitions'),
    ('/usr/local/libexec', f'{root}/usr/local/libexec'),
    ('/etc/initcpio', f'{root}/etc/initcpio'),
    ('/etc/mkinitcpio.conf.d', f'{root}/etc/mkinitcpio.conf.d'),
    ('/etc/rog-helper', f'{root}/etc/rog-helper'),
    ('/etc/systemd/system', f'{root}/etc/systemd/system'),
    ('/usr/bin/omarchy-boot-rebuild', f'{root}/missing-rebuild'),
   ]:
    rem_script = rem_script.replace(orig, repl)
   res = subprocess.run(['bash', '-euo', 'pipefail', '-s'], input=rem_script, env=env, capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertTrue(live_cfg.is_file())
   self.assertEqual(live_cfg.read_text(), 'high ff00aa\n')

 def test_unlock_lighting_short_write_during_restore_never_truncates_live_boot_file(self):
  import subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_raw = (scripts/'write-unlock-lighting').read_text()

  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   fake_bin = root/'fake-bin'
   fake_bin.mkdir()
   real_cp = subprocess.check_output(['which', 'cp'], text=True).strip()
   # Simulate a silent short write whenever copying into a staged restore temp file.
   cp_wrap = fake_bin/'cp'
   cp_wrap.write_text(
    '#!/bin/bash\n'
    'last="${!#}"\n'
    'case "$last" in\n'
    '  */.rog-helper-restore.*)\n'
    '    printf "BAD" > "$last"\n'
    '    exit 0\n'
    '    ;;\n'
    'esac\n'
    f'exec "{real_cp}" "$@"\n'
   )
   cp_wrap.chmod(0o755)
   env = dict(os.environ, PATH=f'{fake_bin}:{os.environ.get("PATH", "")}')

   for sub in ('run', 'boot/EFI/Linux', 'etc/rog-helper'):
    (root/sub).mkdir(parents=True, exist_ok=True)
   live_cfg = root/'etc/rog-helper/unlock-lighting'
   live_cfg.write_text('medium logo\n')
   live_cfg.chmod(0o644)
   esp_efi = root/'boot/EFI/Linux/omarchy_linux-omarchy.efi'
   esp_efi.write_bytes(b'original-working-efi-payload')
   fail_rebuild = root/'fail-rebuild'
   fail_rebuild.write_text(
    '#!/bin/bash\n'
    f'printf "new-but-intact-efi-payload" > "{esp_efi}"\n'
    'exit 1\n'
   )
   fail_rebuild.chmod(0o755)

   w = root/'writer'
   w.write_text(
    writer_raw
    .replace('dir=/etc/rog-helper', f'dir={root}/etc/rog-helper')
    .replace('boot_store=/var/lib/omarchy/boot', f'boot_store={root}/var/lib/omarchy/boot')
    .replace('/run/rog-helper-write.XXXXXX', f'{root}/run/rog-helper-write.XXXXXX')
    .replace('boot_roots=(/boot)', f'boot_roots=({root}/boot)')
    .replace('/usr/bin/omarchy-boot-partitions', f'{root}/missing-partitions')
    .replace('/usr/bin/omarchy-boot-rebuild', str(fail_rebuild))
   )
   w.chmod(0o755)
   res = subprocess.run([str(w), 'low', '112233'], env=env, capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   # Short write was caught during staging; live EFI file was never truncated to "BAD".
   self.assertEqual(esp_efi.read_bytes(), b'new-but-intact-efi-payload')
   # No leftover staging files remain in /boot/EFI/Linux.
   self.assertEqual(list((root/'boot/EFI/Linux').glob('.rog-helper-restore.*')), [])
   # Recovery data is retained because verification failed.
   self.assertIn('retaining recovery data', res.stderr)
   retained = list((root/'run').glob('rog-helper-write.*'))
   self.assertEqual(len(retained), 1)

 def test_unlock_lighting_replacement_and_verification_failure_retain_recovery_data(self):
  import subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  writer_raw = (scripts/'write-unlock-lighting').read_text()

  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   fake_bin = root/'fake-bin'
   fake_bin.mkdir()
   real_mv = subprocess.check_output(['which', 'mv'], text=True).strip()
   # Fail atomic mv only when replacing the ESP EFI file from a staged restore file.
   mv_wrap = fake_bin/'mv'
   mv_wrap.write_text(
    '#!/bin/bash\n'
    'for a in "$@"; do\n'
    '  case "$a" in */.rog-helper-restore.*) exit 1 ;; esac\n'
    'done\n'
    f'exec "{real_mv}" "$@"\n'
   )
   mv_wrap.chmod(0o755)
   env = dict(os.environ, PATH=f'{fake_bin}:{os.environ.get("PATH", "")}')

   for sub in ('run', 'boot/EFI/Linux', 'etc/rog-helper'):
    (root/sub).mkdir(parents=True, exist_ok=True)
   live_cfg = root/'etc/rog-helper/unlock-lighting'
   live_cfg.write_text('medium logo\n')
   live_cfg.chmod(0o644)
   esp_efi = root/'boot/EFI/Linux/omarchy_linux-omarchy.efi'
   esp_efi.write_bytes(b'prior-efi-bytes')
   fail_rebuild = root/'fail-rebuild'
   fail_rebuild.write_text(
    '#!/bin/bash\n'
    f'printf "changed-efi-bytes" > "{esp_efi}"\n'
    'exit 1\n'
   )
   fail_rebuild.chmod(0o755)

   w = root/'writer'
   w.write_text(
    writer_raw
    .replace('dir=/etc/rog-helper', f'dir={root}/etc/rog-helper')
    .replace('boot_store=/var/lib/omarchy/boot', f'boot_store={root}/var/lib/omarchy/boot')
    .replace('/run/rog-helper-write.XXXXXX', f'{root}/run/rog-helper-write.XXXXXX')
    .replace('boot_roots=(/boot)', f'boot_roots=({root}/boot)')
    .replace('/usr/bin/omarchy-boot-partitions', f'{root}/missing-partitions')
    .replace('/usr/bin/omarchy-boot-rebuild', str(fail_rebuild))
   )
   w.chmod(0o755)
   res = subprocess.run([str(w), 'high', 'abcdef'], env=env, capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertEqual(list((root/'boot/EFI/Linux').glob('.rog-helper-restore.*')), [])
   self.assertIn('retaining recovery data', res.stderr)
   self.assertEqual(len(list((root/'run').glob('rog-helper-write.*'))), 1)

 def test_remove_unlock_lighting_rolls_back_and_succeeds_in_sandbox(self):
  import re, subprocess
  scripts = Path(__file__).resolve().parents[1]/'scripts'
  remover = (scripts/'remove-unlock-lighting.sh').read_text()
  m_rem = re.search(r"<<'ROOT_REMOVE'\n(.*?)\nROOT_REMOVE\n", remover, re.S)
  self.assertIsNotNone(m_rem)

  with tempfile.TemporaryDirectory() as tmp:
   root = Path(tmp)
   for sub in (
    'run', 'boot/EFI/Linux', 'var/lib/omarchy/boot/images/linux-omarchy-old',
    'var/lib/omarchy/boot/current', 'var/lib/omarchy/boot/published', 'var/lib/omarchy/boot/tmp',
    'usr/local/libexec', 'etc/initcpio/hooks', 'etc/initcpio/install',
    'etc/mkinitcpio.conf.d', 'etc/rog-helper', 'etc/systemd/system/z13-login-keyboard-light.service.d',
   ):
    (root/sub).mkdir(parents=True, exist_ok=True)
   # Seed installed files + boot store + ESP.
   cfg = root/'etc/rog-helper/unlock-lighting'
   cfg.write_text('medium ff7700\n')
   cfg.chmod(0o644)
   hook = root/'etc/initcpio/hooks/rog-z13-keyboard'
   hook.write_text('# hook\n')
   hook.chmod(0o644)
   writer_bin = root/'usr/local/libexec/rog-helper-write-unlock-lighting'
   writer_bin.write_text('#!/bin/bash\n')
   writer_bin.chmod(0o755)
   old_img = root/'var/lib/omarchy/boot/images/linux-omarchy-old/initramfs.img'
   old_img.write_bytes(b'prior-store-img')
   cur_link = root/'var/lib/omarchy/boot/current/linux-omarchy'
   cur_link.symlink_to('../images/linux-omarchy-old')
   esp_efi = root/'boot/EFI/Linux/omarchy_linux-omarchy.efi'
   esp_efi.write_bytes(b'prior-esp-efi')

   fail_rebuild = root/'fail-rebuild'
   fail_rebuild.write_text(
    '#!/bin/bash\n'
    f'mkdir -p "{root}/var/lib/omarchy/boot/images/linux-omarchy-new"\n'
    f'printf "new-img" > "{root}/var/lib/omarchy/boot/images/linux-omarchy-new/initramfs.img"\n'
    f'ln -sfn "../images/linux-omarchy-new" "{cur_link}"\n'
    f'printf "mutated-esp" > "{esp_efi}"\n'
    'exit 1\n'
   )
   fail_rebuild.chmod(0o755)

   def make_sandbox(rebuild_bin):
    s = m_rem.group(1)
    for orig, repl in [
     ('/run/rog-helper-remove.XXXXXX', f'{root}/run/rog-helper-remove.XXXXXX'),
     ('boot_store=/var/lib/omarchy/boot', f'boot_store={root}/var/lib/omarchy/boot'),
     ('boot_roots=(/boot)', f'boot_roots=({root}/boot)'),
     ('/usr/bin/omarchy-boot-partitions', f'{root}/missing-partitions'),
     ('/usr/bin/omarchy-boot-sync', f'{root}/missing-sync'),
     ('/usr/local/libexec', f'{root}/usr/local/libexec'),
     ('/etc/initcpio', f'{root}/etc/initcpio'),
     ('/etc/mkinitcpio.conf.d', f'{root}/etc/mkinitcpio.conf.d'),
     ('/etc/rog-helper', f'{root}/etc/rog-helper'),
     ('/etc/systemd/system', f'{root}/etc/systemd/system'),
     ('systemctl daemon-reload', 'true'),
     ('/usr/bin/omarchy-boot-rebuild', str(rebuild_bin)),
    ]:
     s = s.replace(orig, repl)
    return s

   # 1) Failed rebuild during removal must restore all files, modes, boot store, and ESP.
   res = subprocess.run(['bash', '-euo', 'pipefail', '-s'], input=make_sandbox(fail_rebuild), capture_output=True, text=True)
   self.assertNotEqual(res.returncode, 0)
   self.assertEqual(cfg.read_text(), 'medium ff7700\n')
   self.assertEqual(hook.read_text(), '# hook\n')
   self.assertEqual(writer_bin.stat().st_mode & 0o777, 0o755)
   self.assertEqual(os.readlink(cur_link), '../images/linux-omarchy-old')
   self.assertEqual(old_img.read_bytes(), b'prior-store-img')
   self.assertEqual(esp_efi.read_bytes(), b'prior-esp-efi')
   self.assertFalse((root/'var/lib/omarchy/boot/images/linux-omarchy-new').exists())
   self.assertEqual(list((root/'run').glob('rog-helper-remove.*')), [])

   # 2) Successful rebuild completes removal cleanly.
   ok_rebuild = root/'ok-rebuild'
   ok_rebuild.write_text('#!/bin/bash\nexit 0\n')
   ok_rebuild.chmod(0o755)
   res = subprocess.run(['bash', '-euo', 'pipefail', '-s'], input=make_sandbox(ok_rebuild), capture_output=True, text=True)
   self.assertEqual(res.returncode, 0, res.stderr)
   self.assertFalse(cfg.exists())
   self.assertFalse(hook.exists())
   self.assertFalse(writer_bin.exists())
   self.assertEqual(list((root/'run').glob('rog-helper-remove.*')), [])

 def test_login_boot_and_restore_round_trip(self):
  with tempfile.TemporaryDirectory() as tmp:
   login_cfg = Path(tmp)/'login-lighting.json'
   restore_cfg = Path(tmp)/'login-lighting-restore.json'
   login_cfg.write_text(json.dumps({'brightness': '1', 'mode': 'custom', 'custom': '#ff7700'}))
   keyboard = {
    'name': 'Keyboard',
    'path': '/xyz/ljones/aura/1a30',
    'brightness': 3,
    'color': '#00ff00',
    'effect': [0, 0, [0, 255, 0], [0, 0, 0], 'Med', 'Forward'],
   }
   set_calls = []
   with (mock.patch.object(backend, 'LOGIN_SETTINGS', login_cfg),
         mock.patch.object(backend, 'LOGIN_RESTORE', restore_cfg),
         mock.patch.object(backend, 'UNLOCK_LIGHTING_CONFIG', Path(tmp)/'missing'),
         mock.patch.object(backend, 'keyboard_theme_lock', lambda: contextlib.nullcontext()),
         mock.patch.object(backend, 'aura_devices', return_value=[keyboard]),
         mock.patch.object(backend, 'set_property', side_effect=lambda *a: set_calls.append(a))):
    backend.action(['login-boot'])
    self.assertTrue(restore_cfg.is_file())
    self.assertTrue(any(c[1] == 'Brightness' and c[3] == '1' for c in set_calls))
    set_calls.clear()
    backend.action(['login-restore'])
    self.assertFalse(restore_cfg.exists())
    self.assertTrue(any(c[1] == 'Brightness' and c[3] == 3 for c in set_calls))

if __name__=='__main__': unittest.main()
