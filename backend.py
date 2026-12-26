#!/usr/bin/env python3
"""ROG Helper: unprivileged clients of existing ASUS / power-profile services."""
import concurrent.futures
from contextlib import contextmanager
import glob
import hashlib
import html
import json
import os
import shutil
import fcntl
import re
import selectors
import stat
import subprocess
import sys
import time
from pathlib import Path
import fnlock
import helper_update
import power_state

DEST = 'xyz.ljones.Asusd'
IFACE = 'xyz.ljones.Aura'
PLATFORM = 'xyz.ljones.Platform'
MODES = {0: 'Static', 1: 'Breathe', 10: 'Pulse'}
CONFIG_HOME = Path(os.environ.get('XDG_CONFIG_HOME') or Path.home()/'.config')
STATE_HOME = Path(os.environ.get('XDG_STATE_HOME') or Path.home()/'.local/state')
STATE_DIR = power_state.STATE_DIR
LIGHTBAR_STATE = STATE_DIR / 'lightbar.json'
THEME_COLORS = STATE_HOME / 'omarchy/current/theme/colors.toml'
THEME_HOOK = CONFIG_HOME / 'omarchy/hooks/theme-set.d/90-rog-helper-theme.sh'
THEME_HOOK_MARKER = '# managed-by: rog-helper'
LEGACY_THEME_HOOK_HEADER = (
    '#!/usr/bin/env bash\n'
    "# Omarchy invokes theme-set hooks after applying the theme's keyboard RGB.\n"
)
THEME_ROLES = {'accent': ('accent', 'color4'), 'foreground': ('foreground', 'color7'),
               'urgent': ('red', 'color1')}
Z13_MODES = {0:'static',1:'breathe',2:'cycle',3:'rainbow'}
HWMON_DIR = Path('/sys/class/hwmon')
SENSOR_DRIVERS = frozenset({
    'asus', 'asus_custom_fan_curve', 'asus-ec-sensors',
    'k10temp', 'coretemp', 'amdgpu', 'i915', 'xe', 'nouveau',
})


def z13_binary():
    return shutil.which('z13ctl')


def lightbar_saved():
    try:
        state=json.loads(read(LIGHTBAR_STATE, limit=4096) or '')
        if state['brightness'] not in (0,1,2,3) or state['mode'] not in Z13_MODES or not re.fullmatch('#[0-9a-fA-F]{6}',state['color']):
            raise ValueError('Invalid saved state')
        return state
    except (OSError,ValueError,KeyError,TypeError):
        return {'brightness':2,'mode':0,'color':'#00eeee'}


def lightbar_device():
    available=bool(z13_binary())
    return dict(path='z13ctl:lightbar',name='Lightbar',brightnessLevels=[0,1,2,3],
        modes=[{'value':k,'label':v.title()} for k,v in Z13_MODES.items()],
        available=available, note=('z13ctl · last applied settings; reapply after resume if needed' if available else
        'Rear lightbar needs z13ctl. asusd accepted commands but did not light it on GZ302EA.'), **lightbar_saved())


def apply_lightbar(kind,value):
    binary=z13_binary()
    if not binary: raise ValueError('Install z13ctl and configure lightbar permissions; see README')
    if 'GZ302EA' not in (read('/sys/class/dmi/id/product_name') or ''):
        raise ValueError('z13ctl fallback is verified only for GZ302EA')
    STATE_DIR.mkdir(parents=True,exist_ok=True,mode=0o700)
    with (STATE_DIR/'lightbar.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        state=lightbar_saved()
        if kind=='brightness':
            n=int(value)
            if n not in (0,1,2,3): raise ValueError('Unsupported brightness')
            state['brightness']=n
        elif kind=='mode':
            n=int(value)
            if n not in Z13_MODES: raise ValueError('Unsupported mode')
            state['mode']=n
        elif kind=='color':
            if not re.fullmatch('#[0-9a-fA-F]{6}',value): raise ValueError('Invalid RGB color')
            state['color']=value
        if state['brightness']==0:
            run(binary,'--device','lightbar','off')
        else:
            run(binary,'--device','lightbar','apply','--mode',Z13_MODES[state['mode']],
                '--color',state['color'][1:],'--brightness',['off','low','medium','high'][state['brightness']])
        fnlock.atomic_write(LIGHTBAR_STATE, json.dumps(state))



def run(*args):
    p = subprocess.run(args, text=True, capture_output=True, timeout=8)
    if p.returncode:
        raise RuntimeError(p.stderr.strip() or p.stdout.strip() or f'{args[0]} failed')
    return p.stdout.strip()


def read(path, limit=65536):
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY), 'rb') as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                return None
            data = stream.read(limit + 1)
        return data.decode('utf-8').strip() if len(data) <= limit else None
    except (OSError, UnicodeError):
        return None


def clipboard_color():
    """Read one explicit paste outside the shell, with bounded bytes and time."""
    deadline = time.monotonic() + 1
    with subprocess.Popen(['wl-paste', '--no-newline', '--type', 'text'],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                data = bytearray()
                while len(data) <= 7:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        return None
                    chunk = os.read(child.stdout.fileno(), 8 - len(data))
                    if not chunk:
                        if child.wait(timeout=max(0, deadline - time.monotonic())) == 0:
                            if re.fullmatch(rb'#[0-9a-fA-F]{6}', data):
                                return data.decode('ascii').lower()
                        return None
                    data.extend(chunk)
        except subprocess.TimeoutExpired:
            return None
        finally:
            if child.poll() is None:
                child.kill()
    return None


def _valid_rgb(rgb):
    return (
        isinstance(rgb, (list, tuple))
        and len(rgb) == 3
        and all(isinstance(c, int) and not isinstance(c, bool) and 0 <= c <= 255 for c in rgb)
    )


def _valid_led_mode_data(effect):
    return (
        isinstance(effect, (list, tuple))
        and len(effect) >= 6
        and _valid_rgb(effect[2])
        and _valid_rgb(effect[3])
    )


def aura_devices():
    tree = run('busctl', '--system', '--list', 'tree', DEST)
    devices = []
    for path in tree.splitlines():
        if not path.startswith('/xyz/ljones/aura/'):
            continue
        raw = json.loads(run('busctl', '--system', '--json=short', 'call', DEST,
                             path, 'org.freedesktop.DBus.Properties', 'GetAll', 's', IFACE))
        props = {k: v['data'] for k, v in raw['data'][0].items()}
        typ = props.get('DeviceType')
        effect = props.get('LedModeData')
        color = '#%02x%02x%02x' % tuple(effect[2]) if _valid_led_mode_data(effect) else '#4488ff'
        # asusd 6.4: LaptopKeyboard=0, LaptopLightbar=1. Others keep their identity.
        devices.append(dict(path=path, name={0:'Keyboard',1:'Lightbar'}.get(typ, 'Aura device'),
                            brightness=props.get('Brightness'),
                            brightnessLevels=props.get('SupportedBrightness', []),
                            modes=[dict(value=k,label=MODES[k]) for k in props.get('SupportedBasicModes',[]) if k in MODES],
                            effect=effect, mode=props.get('LedMode'),
                            color=color))
    if 'GZ302EA' in (read('/sys/class/dmi/id/product_name') or ''):
        devices=[d for d in devices if d['name']!='Lightbar']
        devices.append(lightbar_device())
    return sorted(devices, key=lambda d: (d["name"] != "Keyboard", d["path"]))


def sensors():
    values=[]
    for hw in sorted(HWMON_DIR.glob('hwmon*')):
        name=read(hw/'name')
        if name not in SENSOR_DRIVERS:
            continue
        for f in sorted(hw.glob('fan*_input'))+sorted(hw.glob('temp*_input')):
            try:
                val=read(f)
                if val is None:
                    continue
                raw_num=int(val)
            except (ValueError,OSError):
                continue
            istemp=f.name.startswith('temp')
            label=read(f.with_name(f.name.replace('_input','_label'))) or (name+' '+f.name.split('_')[0])
            values.append(dict(label=label,value=round(raw_num/1000,1) if istemp else raw_num,unit='°C' if istemp else 'RPM'))
    return values


def profiles():
    text=run('powerprofilesctl','list')
    return {'profiles':re.findall(r'^\s*\*?\s*([a-z][a-z-]+):\s*$',text,re.M),'profile':run('powerprofilesctl','get')}


def one_shot_supported():
    try:
        info = run('busctl', '--system', 'introspect', DEST, '/xyz/ljones', PLATFORM)
        return re.search(r'(?m)^\.OneShotFullCharge\s+method\s', info) is not None
    except (OSError, RuntimeError, subprocess.TimeoutExpired):
        return False


def charge_once():
    if power_state.on_battery() is not False:
        raise ValueError('Plug in the charger before starting a one-time charge.')
    batteries = [p for p in power_state.POWER_SUPPLY.glob('BAT*')
                 if read(p/'type') == 'Battery']
    if len(batteries) != 1:
        raise ValueError('Could not identify the internal battery.')
    threshold = batteries[0]/'charge_control_end_threshold'
    limit = power_state.number(threshold)
    if limit is None or not 20 <= limit < 100:
        raise ValueError('One-time charging needs a charge limit below 100%.')
    # Call the same method as `asusctl battery oneshot` with no percent argument.
    # asusd preserves the normal limit and restores it when AC is disconnected.
    run('busctl', '--system', 'call', DEST, '/xyz/ljones', PLATFORM, 'OneShotFullCharge')
    if power_state.number(threshold) != 100:
        raise RuntimeError('The temporary 100% limit was not confirmed.')
    return f'Charging to 100% once. Unplugging restores your {limit}% limit.'


def status():
    result={'model':read('/sys/class/dmi/id/product_name') or 'Unknown model', 'errors':[], 'fnlock':fnlock.status()}
    result['loginLighting'] = login_lighting()
    result['keyboardThemeRole'] = keyboard_theme_role()
    jobs={'devices':aura_devices,'power':profiles,'sensors':sensors}
    with concurrent.futures.ThreadPoolExecutor() as pool:
        futures={k:pool.submit(v) for k,v in jobs.items()}
        for k,f in futures.items():
            try: result[k]=f.result()
            except (RuntimeError,OSError,ValueError,subprocess.TimeoutExpired) as e:
                result[k]=[] if k!='power' else {'profiles':[],'profile':''}
                result['errors'].append(k+': '+str(e))
    result['batteries']=[]
    for battery in glob.glob('/sys/class/power_supply/*'):
        if read(battery+'/type')!='Battery': continue
        result['batteries'].append(dict(name=Path(battery).name,capacity=read(battery+'/capacity'),
            status=read(battery+'/status'),limit=read(battery+'/charge_control_end_threshold'),
            **power_state.battery_readings(Path(battery))))
    result['onBattery'] = power_state.on_battery()
    result['chargeOnce'] = (sum(b['name'].startswith('BAT') for b in result['batteries']) == 1
                            and one_shot_supported())
    result['refresh'] = power_state.refresh_status(result['onBattery'])
    result['powerLimits'] = power_state.power_limits()
    result['platformProfile']=read('/sys/firmware/acpi/platform_profile')
    return result


def set_property(path, prop, signature, *values):
    return run('busctl','--system','set-property',DEST,path,IFACE,prop,signature,*map(str,values))


def keyboard_theme_role():
    role = read(STATE_DIR/'keyboard-theme-role', limit=32)
    return role if role in THEME_ROLES else ''


@contextmanager
def keyboard_theme_lock():
    STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (STATE_DIR/'keyboard-theme.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def theme_role_color(role):
    if role not in THEME_ROLES:
        raise ValueError('Unsupported keyboard theme color')
    colors = dict(re.findall(r"""(?m)^\s*(accent|foreground|red|color[147])\s*=\s*["']?(#[0-9a-fA-F]{6})\b""",
                             read(THEME_COLORS) or ''))
    preferred, fallback = THEME_ROLES[role]
    color = colors.get(preferred) or colors.get(fallback)
    if not color:
        raise ValueError('The active theme is missing that color')
    return color.lower()


def is_managed_theme_hook(text):
    return (
        any(line.strip() == THEME_HOOK_MARKER for line in text.splitlines())
        or (text.startswith(LEGACY_THEME_HOOK_HEADER)
            and 'omarchy/plugins/rog-helper/backend.py' in text)
    )


def install_theme_hook():
    script = Path(__file__).resolve().parent/'scripts'/THEME_HOOK.name
    desired = script.read_text()
    if THEME_HOOK.is_symlink():
        raise ValueError('A different ROG Helper theme hook already exists')
    if THEME_HOOK.exists():
        try:
            existing = THEME_HOOK.read_text()
        except UnicodeDecodeError as e:
            raise ValueError('A different ROG Helper theme hook already exists') from e
        if existing == desired:
            return
        if not is_managed_theme_hook(existing):
            raise ValueError('A different ROG Helper theme hook already exists')
        fnlock.atomic_write(THEME_HOOK, desired, mode=0o755)
        return
    run('omarchy', 'hook', 'install', 'theme-set', str(script))


def apply_aura_effect(device, kind, value):
    raw_effect = device.get('effect')
    if not _valid_led_mode_data(raw_effect):
        raise ValueError('Unsupported Aura effect payload')
    effect = list(raw_effect)
    if kind == 'mode':
        mode = int(value)
        if mode not in [x['value'] for x in device['modes']]:
            raise ValueError('Unsupported mode')
        effect[0] = mode
    else:
        if not re.fullmatch('#[0-9a-fA-F]{6}', value):
            raise ValueError('Invalid RGB color')
        effect[2] = [int(value[i:i+2], 16) for i in (1, 3, 5)]
    set_property(device['path'], 'LedModeData', '(uu(yyy)(yyy)ss)', effect[0], effect[1],
                 *effect[2], *effect[3], effect[4], effect[5])


def follow_keyboard_theme(path, role):
    with keyboard_theme_lock():
        devices = [d for d in aura_devices() if d['name'] == 'Keyboard']
        if len(devices) != 1 or devices[0]['path'] != path:
            raise ValueError('Theme following is available for the ASUS laptop keyboard')
        color = theme_role_color(role)
        install_theme_hook()
        apply_aura_effect(devices[0], 'color', color)
        fnlock.atomic_write(STATE_DIR/'keyboard-theme-role', role + '\n')


def refresh_keyboard_theme():
    if not keyboard_theme_role():
        return
    with keyboard_theme_lock():
        role = keyboard_theme_role()
        if not role:
            return
        keyboards = [d for d in aura_devices() if d['name'] == 'Keyboard']
        if len(keyboards) != 1:
            return
        apply_aura_effect(keyboards[0], 'color', theme_role_color(role))


def charge_limit_available():
    return any(
        read(battery / 'type') == 'Battery' and read(battery / 'charge_control_end_threshold') is not None
        for battery in power_state.POWER_SUPPLY.glob('BAT*')
    )


LOGIN_SETTINGS = STATE_DIR / 'login-lighting.json'
LOGIN_RESTORE = STATE_DIR / 'login-lighting-restore.json'
UNLOCK_LIGHTING_WRITER = Path('/usr/local/libexec/rog-helper-write-unlock-lighting')
UNLOCK_LIGHTING_WRITER_SHA256 = helper_update.CURRENT


def verify_unlock_lighting_writer(path=None, require_root=True):
    target = UNLOCK_LIGHTING_WRITER if path is None else Path(path)
    try:
        fd = os.open(str(target), os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return False
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return False
        if require_root and st.st_uid != 0:
            return False
        if st.st_mode & 0o022:
            return False
        if st.st_size > 65536:
            return False
        with os.fdopen(fd, 'rb') as handle:
            fd = -1
            data = handle.read(65537)
    except OSError:
        return False
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
    return hashlib.sha256(data).hexdigest() == UNLOCK_LIGHTING_WRITER_SHA256
UNLOCK_LIGHTING_CONFIG = Path('/etc/rog-helper/unlock-lighting')
UNLOCK_LEVEL_TO_BRIGHTNESS = {'off': '0', 'low': '1', 'medium': '2', 'high': '3'}
BRIGHTNESS_TO_UNLOCK_LEVEL = {v: k for k, v in UNLOCK_LEVEL_TO_BRIGHTNESS.items()}


def _read_json_dict(path, limit=4096):
    raw = read(path, limit=limit)
    if not raw:
        return {}
    try:
        data = json.loads(raw)
    except ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def unlock_lighting_applied():
    raw = read(UNLOCK_LIGHTING_CONFIG, limit=128)
    if not raw:
        return None
    parts = raw.split()
    if len(parts) != 2:
        return None
    level, color = parts[0].lower(), parts[1].lower()
    brightness = UNLOCK_LEVEL_TO_BRIGHTNESS.get(level)
    if brightness is None:
        return None
    if color != 'logo' and not re.fullmatch('[0-9a-f]{6}', color):
        return None
    return {'brightness': brightness, 'color': 'logo' if color == 'logo' else f'#{color}'}


def login_lighting():
    settings = {'brightness': '2', 'mode': 'desktop', 'custom': '#ffffff'}
    saved = _read_json_dict(LOGIN_SETTINGS, limit=1024)
    if str(saved.get('brightness', '')) in BRIGHTNESS_TO_UNLOCK_LEVEL:
        settings['brightness'] = str(saved['brightness'])
    if saved.get('mode') in ('desktop', 'logo', 'custom'):
        settings['mode'] = saved['mode']
    if isinstance(saved.get('custom'), str) and re.fullmatch('#[0-9a-fA-F]{6}', saved['custom']):
        settings['custom'] = saved['custom'].lower()
    palette = read('/var/lib/omarchy/login/colors') or ''
    accent = re.search(r'^accent=(#[0-9a-fA-F]{6})$', palette, re.M)
    settings['logo'] = accent[1].lower() if accent else '#a8cd76'
    settings['unlockHelperStatus'] = helper_update.status()
    settings['unlockHelperInstalled'] = settings['unlockHelperStatus'] == 'current'
    settings['unlockApplied'] = unlock_lighting_applied()
    return settings


def login_keyboard():
    return next((device for device in aura_devices() if device['name'] == 'Keyboard'), None)


def restore_login_effect(keyboard, snapshot):
    effect = snapshot['effect']
    if _valid_led_mode_data(effect):
        set_property(keyboard['path'], 'LedModeData', '(uu(yyy)(yyy)ss)',
                     effect[0], effect[1], *effect[2], *effect[3], effect[4], effect[5])
    set_property(keyboard['path'], 'Brightness', 'u', snapshot['brightness'])


def apply_login_lighting(keyboard):
    settings = login_lighting()
    if settings['mode'] != 'desktop' and settings['brightness'] != '0':
        color = settings['logo' if settings['mode'] == 'logo' else 'custom']
        effect = keyboard['effect']
        if not _valid_led_mode_data(effect):
            raise ValueError('Keyboard color is unavailable')
        static = [0, *effect[1:]]
        apply_aura_effect({**keyboard, 'effect': static}, 'color', color)
    set_property(keyboard['path'], 'Brightness', 'u', settings['brightness'])


def login_lighting_action(kind, values):
    with keyboard_theme_lock():
        if kind == 'login-setting':
            key, value = values
            valid = {
                'brightness': value in BRIGHTNESS_TO_UNLOCK_LEVEL,
                'mode': value in ('desktop', 'logo', 'custom'),
                'custom': bool(re.fullmatch('#[0-9a-fA-F]{6}', value)),
            }
            if not valid.get(key):
                raise ValueError('Invalid login lighting setting')
            settings = login_lighting()
            stored = {k: settings[k] for k in ('brightness', 'mode', 'custom')}
            stored[key] = value.lower() if key == 'custom' else value
            fnlock.atomic_write(LOGIN_SETTINGS, json.dumps(stored))
            return 'Color selected. Apply at disk unlock to use it on startup.' if key == 'custom' else 'Login lighting saved'
        if kind == 'login-sync-unlock':
            settings = login_lighting()
            level = BRIGHTNESS_TO_UNLOCK_LEVEL[settings['brightness']]
            if settings['mode'] == 'logo':
                color = 'logo'
            elif settings['mode'] == 'custom':
                color = settings['custom'][1:]
            else:
                keyboard = login_keyboard()
                if not keyboard:
                    raise ValueError('Attach the keyboard to save its desktop color')
                kb_color = str(keyboard.get('color') or '')
                if not re.fullmatch('#[0-9a-fA-F]{6}', kb_color):
                    raise ValueError('Keyboard color is unavailable')
                color = kb_color[1:].lower()
            if not verify_unlock_lighting_writer():
                raise RuntimeError('Disk unlock lighting helper is missing or differs from the reviewed snapshot')
            command = ['/usr/bin/pkexec', str(UNLOCK_LIGHTING_WRITER), level, color]
            subprocess.run(['/usr/bin/omarchy-shell', '-q', 'omarchy.polkit', 'expect',
                            ' '.join(command[1:]), 'Save ROG Helper keyboard lighting for disk unlock'],
                           timeout=5, check=False)
            result = subprocess.run(command, capture_output=True, text=True, timeout=240)
            if result.returncode:
                raise RuntimeError(result.stderr.strip().splitlines()[-1] if result.stderr.strip()
                                   else 'Could not update the disk unlock lighting')
            return 'Disk unlock lighting saved for next startup'
        boot = read('/proc/sys/kernel/random/boot_id')
        keyboard = login_keyboard()
        if kind == 'login-restore':
            snapshot = _read_json_dict(LOGIN_RESTORE, limit=4096)
            if keyboard and snapshot.get('boot') == boot and 'brightness' in snapshot and 'effect' in snapshot:
                restore_login_effect(keyboard, snapshot)
                LOGIN_RESTORE.unlink(missing_ok=True)
            return
        if kind == 'login-boot':
            for _ in range(12):
                if keyboard:
                    break
                time.sleep(0.25)
                keyboard = login_keyboard()
            if not keyboard:
                return
            snapshot = {key: keyboard[key] for key in ('brightness', 'effect')}
            snapshot['boot'] = boot
            existing = _read_json_dict(LOGIN_RESTORE, limit=4096)
            if existing.get('boot') != boot:
                fnlock.atomic_write(LOGIN_RESTORE, json.dumps(snapshot))
            apply_login_lighting(keyboard)
            return
        if not keyboard:
            raise ValueError('Attach the keyboard to preview login lighting')
        try:
            apply_login_lighting(keyboard)
            time.sleep(3)
        finally:
            restore_login_effect(keyboard, keyboard)
        return 'Preview finished'


def action(args):
    kind,*values=args
    if kind == 'login-update-helper' and not values:
        return helper_update.update()
    if (kind == 'login-setting' and len(values) == 2) or (kind in ('login-test', 'login-boot', 'login-restore', 'login-sync-unlock') and not values):
        return login_lighting_action(kind, values)
    if kind=='fnlock' and len(values)==1:
        return {'function': 'Function keys', 'media': 'Media keys'}[fnlock.change(values[0])]
    elif kind=='fnlock-hotkey' and len(values)==1:
        return fnlock_hotkey(values[0])
    elif kind=='keyboard-theme-role' and len(values)==2:
        follow_keyboard_theme(*values)
    elif kind=='theme-changed' and not values:
        refresh_keyboard_theme()
    elif kind=='charge-once' and not values:
        return charge_once()
    elif kind=='auto-refresh' and len(values)==1:
        power_state.change_refresh(values[0])
    elif kind=='refresh-sync' and not values:
        power_state.sync_refresh()
    elif kind=='profile' and len(values)==1:
        if values[0] not in profiles()['profiles']: raise ValueError('Unsupported power profile')
        run('powerprofilesctl','set',values[0])
    elif kind=='charge' and len(values)==1:
        value=int(values[0])
        if value not in (60,80,100): raise ValueError('Choose 60, 80 or 100 percent')
        if not charge_limit_available(): raise ValueError('Charge limit unavailable')
        run('asusctl','battery','limit',str(value))
    elif kind in ('brightness','mode','color') and len(values)==2:
        path,value=values
        if path=='z13ctl:lightbar':
            return apply_lightbar(kind,value)
        devices={x['path']:x for x in aura_devices()}
        if path not in devices: raise ValueError('Aura device disappeared')
        device=devices[path]
        if kind=='brightness':
            level=int(value)
            if level not in device['brightnessLevels']: raise ValueError('Unsupported brightness')
            set_property(path,'Brightness','u',level)
        elif device.get('name') == 'Keyboard':
            with keyboard_theme_lock():
                # Re-read after the lock in case a theme change updated the effect.
                keyboard = next((d for d in aura_devices() if d['path'] == path), None)
                if keyboard is None:
                    raise ValueError('Aura device disappeared')
                apply_aura_effect(keyboard, kind, value)
                if kind == 'color':
                    (STATE_DIR/'keyboard-theme-role').unlink(missing_ok=True)
        else:
            apply_aura_effect(device, kind, value)
    else:
        raise ValueError('Unknown action or invalid arguments')


def fnlock_hotkey(key):
    if not fnlock.supported() or not fnlock.SETUP.is_file():
        raise RuntimeError('Optional Z13 Fn Lock is not set up.')
    with fnlock.lock():
        fnlock.check_setup()
        fnlock.check_applied('media', require_keyboard=True)
        if key == 'profile':
            power = profiles()
            choices = [p for p in ('power-saver', 'balanced', 'performance') if p in power['profiles']]
            if not choices:
                raise RuntimeError('No supported power profiles are available.')
            current = choices.index(power['profile']) if power['profile'] in choices else -1
            target = choices[(current + 1) % len(choices)]
            run('powerprofilesctl', 'set', target)
            return 'Power profile: ' + target
        if key == 'airplane':
            raw = run('rfkill', '--json')
            try:
                payload = json.loads(raw) if raw else {}
            except ValueError as e:
                raise RuntimeError('Could not read wireless radio state.') from e
            radios = payload.get('rfkilldevices') if isinstance(payload, dict) else None
            if not isinstance(radios, list) or not radios:
                raise RuntimeError('No wireless radios are available.')
            block = any(isinstance(radio, dict) and radio.get('soft') == 'unblocked' for radio in radios)
            run('rfkill', 'block' if block else 'unblock', 'all')
            return 'Airplane mode on' if block else 'Airplane mode off'
        raise ValueError('Unknown Fn Lock hotkey')


def notify(message):
    try:
        subprocess.run(['notify-send', 'ROG Helper', html.escape(message, quote=False)], timeout=2, check=False)
    except (OSError, subprocess.TimeoutExpired):
        pass


if __name__=='__main__':
    args = sys.argv[1:]
    notify_action = args == ['fnlock', 'toggle', '--notify'] or args[:1] == ['fnlock-hotkey']
    try:
        if args==['status']: print(json.dumps(status()))
        elif args==['clipboard-color']: print(clipboard_color() or '')
        else:
            if args == ['fnlock', 'toggle', '--notify']:
                args.pop()
            message = action(args)
            if notify_action:
                notify(message or 'Software Fn Lock changed')
            print(json.dumps({'ok':True, 'message':message}))
    except Exception as e:
        if notify_action:
            notify(str(e))
        print(json.dumps({'ok':False,'error':str(e)}))
        sys.exit(1)
