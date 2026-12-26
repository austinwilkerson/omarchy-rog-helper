"""Explicit, offline update of an existing disk-unlock writer only."""
import hashlib
import os
from pathlib import Path
import stat
import subprocess

WRITER = Path('/usr/local/libexec/rog-helper-write-unlock-lighting')
SCRIPTS = Path(__file__).resolve().parent / 'scripts'
# Keep the installer pins and the allowlist in sync when the writer changes.
CURRENT = 'd5a5d453b89e352ad8d77818ef205897a36e939261a57e7803171c142e9ea662'
PREVIOUS = {
    '47bf777bf5e0146051c3c459eb4d1af3d1f74d1b2450f67a89a98681f5109641',
    'cd7da577e9d580b135688f15cf841cfbe9144da3f8698aea3b5da27bedffd48b',
    'f4a5ee54ea5d6117f29103d83b03d0cc7574f9427732f6b4f193d13fc5785619',
}
COMPANIONS = {
    '/etc/initcpio/hooks/rog-z13-keyboard': '7e83792a449f238d723df986d90a494ca09351b98d87d0326f231a5d670c9f66',
    '/etc/initcpio/install/rog-z13-keyboard': '2d19954cbc760aeb0a94c58949a8847570c0357362e631ce1b67c3981dfb23b9',
    '/etc/mkinitcpio.conf.d/zz-rog-z13-keyboard.conf': 'dac489bd55960e1e13d37915304385a0bef4b337499b168a367db49a4e78c474',
}


def read_regular(path, *, system=True):
    with open(path, 'rb', opener=lambda p, flags: os.open(p, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as f:
        st = os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or (system and st.st_uid != 0) or st.st_mode & 0o022:
            raise ValueError('Unsafe helper file')
        data = f.read(65537)
        if len(data) > 65536:
            raise ValueError('Oversize helper file')
        return data


def digest(data):
    return hashlib.sha256(data).hexdigest()


def payload():
    data = read_regular(SCRIPTS / 'write-unlock-lighting', system=False)
    if digest(data) != CURRENT:
        raise ValueError('The bundled helper differs from this release')
    return data


def status():
    try:
        if not os.path.lexists(WRITER):
            return 'missing'
        old = digest(read_regular(WRITER))
        if not WRITER.stat().st_mode & 0o100:
            return 'review'
        if any(digest(read_regular(p)) != sha for p, sha in COMPANIONS.items()):
            return 'review'
        if old == CURRENT:
            return 'current'
        if old in PREVIOUS:
            payload()
            return 'outdated'
    except (OSError, ValueError):
        pass
    return 'review'


# pkexec receives a fixed program and hashes. No plugin path, shell commands,
# environment overrides or boot rebuilds. The payload travels on stdin.
PROGRAM = r"""
import fcntl, hashlib, os, stat, sys, tempfile
from pathlib import Path

target = Path('/usr/local/libexec/rog-helper-write-unlock-lighting')
def check(ok):
    if not ok:
        raise SystemExit('Helper verification failed')

def digest(data):
    return hashlib.sha256(data).hexdigest()

def installed(path):
    info = path.lstat()
    check(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022)
    check(info.st_size <= 65536)
    return digest(path.read_bytes())

parent = target.parent
info = parent.lstat()
check(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022)
fd = os.open(parent, os.O_DIRECTORY | os.O_NOFOLLOW)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
old = installed(target)
check(old in previous)
for name, sha in companions.items():
    check(installed(Path(name)) == sha)
data = sys.stdin.buffer.read(65537)
check(len(data) <= 65536 and digest(data) == current)
with tempfile.TemporaryDirectory(dir=parent) as work:
    staged = Path(work) / 'new'
    with staged.open('xb') as out:
        out.write(data)
        out.flush()
        os.fchmod(out.fileno(), 0o755)
        os.fsync(out.fileno())
    check(installed(staged) == current)
    backup = parent / '.rog-helper-write-unlock-lighting.previous'
    os.link(target, Path(work) / 'old', follow_symlinks=False)
    os.replace(Path(work) / 'old', backup)
    check(installed(backup) == old and installed(target) == old)
    os.fsync(fd)
    os.replace(staged, target)
    try:
        check(installed(target) == current and stat.S_IMODE(target.stat().st_mode) == 0o755)
        os.fsync(fd)
    except BaseException:
        os.replace(backup, target)
        os.fsync(fd)
        raise
"""


def command():
    pins = f'current={CURRENT!r}\nprevious={sorted(PREVIOUS)!r}\ncompanions={COMPANIONS!r}\n'
    return ['/usr/bin/pkexec', '/usr/bin/python3', '-I', '-S', '-c', pins + PROGRAM]


def update():
    if status() != 'outdated':
        raise ValueError('No compatible disk unlock helper update available')
    data = payload()
    cmd = command()
    subprocess.run(['/usr/bin/omarchy-shell', '-q', 'omarchy.polkit', 'expect',
                    ' '.join(cmd[1:]), 'Update the ROG Helper disk unlock lighting writer'],
                   timeout=5, check=False)
    result = subprocess.run(cmd, input=data, capture_output=True, timeout=120)
    if result.returncode in (126, 127):
        raise RuntimeError('System helper update cancelled or not authorized')
    if result.returncode or status() != 'current':
        raise RuntimeError('System helper update could not be verified')
    return 'System helper updated'
