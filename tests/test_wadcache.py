"""Exercise the real game task, command handler and WAD reader with a mock USB drive."""
import os
from pathlib import Path
import re
import subprocess

root = Path(__file__).resolve().parents[1]
out = root / 'build/host'
wad = root / 'tests/data/DOOM1.WAD'
source = wad.read_bytes()
cached = out / 'usb/SYSTEM/CACHE/DOOM/DOOM1.WAD'


def run(mode, status, asked, sd=True, path=wad, frames=False):
    # frames: the firmware has no link_media, so WAD pieces come as 1016-byte frames only.
    env = dict(os.environ, VD_TEST_OLD_BL616='1')
    if frames: env['VD_TEST_FRAMES'] = '1'
    p = subprocess.run([out/'host.exe', path, 'usb-'+mode], cwd=root,
                       env=env, capture_output=True, timeout=60)
    log = (p.stdout+p.stderr).decode(errors='replace')
    (out/f'usb-{mode}{"-frames" if frames else ""}.log').write_text(log)
    assert p.returncode == 0, (mode, p.returncode, log[-1000:])
    line = log.strip().splitlines()[-1]
    print(line, flush=True)
    fields = {k:int(v) for k,v in (item.split('=') for item in line.split()[2:])}
    media = re.search(r'MEDIA portions=(\d+) bad=(\d+) frames=(\d+)', log)
    fields.update(zip(('portions','bad','frames'), map(int, media.groups())))
    assert fields['status'] == status and fields['asked'] == asked
    assert bool(fields['sd_game']) == sd
    assert not (cached.parent/(path.name+'.$$$')).exists()
    if not asked or mode=='decline':
        assert not fields['writes'] and not fields['commits']
    return fields


if __name__ == '__main__':
    cached.parent.mkdir(parents=True,exist_ok=True)
    cached.unlink(missing_ok=True)
    for mode in ('absent','legacy'):
        assert not run(mode,0,0)['usb_reads']
    run('decline',2,1)
    assert not cached.exists()
    result = run('install',3,1,False)
    assert result['commits']==1 and result['sd_before']==len(source)
    assert cached.read_bytes()==source
    # The whole WAD travels as 8 KiB DMA portions written as aligned 8 KiB blocks; a few
    # portions arrive corrupted once and are requested again. Frames: only the short probes.
    assert result['writes']==(len(source)+8191)//8192, result
    assert result['portions']>=result['writes'] and result['bad']>=3 and result['frames']<=8, result
    # Firmware without link_media: the same file by 1016-byte frames.
    cached.unlink()
    result = run('install',3,1,False,frames=True)
    assert result['commits']==1 and result['sd_before']==len(source) and not result['portions']
    assert cached.read_bytes()==source
    result = run('hit',3,0,False)
    assert result['sd_before']==1536 and result['usb_reads']>3
    slot = out / 'card-usb/D1SAVE0.DSG'
    slot.unlink(missing_ok=True)
    def play(mode, event):
        assert run(mode,3,0,False)['sd_before']==1536
        log = (out/f'usb-{mode}.log').read_text()
        assert 'RESULT state=2 level=1:1' in log
        match = re.search(event+r' ammo=(\d+) x=(-?\d+) y=(-?\d+) time=(\d+)',log)
        return tuple(map(int, match.groups()))
    ammo,x,y,tick = play('save','SAVED')
    assert slot.stat().st_size>0
    # LOADED is sampled at the first rendered frame after the simulation
    # resumes. Movement and firing can already have advanced a few tics.
    ammo2,x2,y2,tick2 = play('load','LOADED')
    assert 0<=tick2-tick<=4 and 0<=ammo-ammo2<=1
    assert abs(x2-x)<(32<<16) and abs(y2-y)<(32<<16)
    assert cached.read_bytes()==source
    # Optional local IWAD. The second choice must use a separate USB file.
    doom2 = root / 'dist/SD/DOOM VDAC4/DOOM2.WAD'
    if doom2.is_file():
        other = cached.with_name(doom2.name)
        other.unlink(missing_ok=True)
        result = run('doom2-install',3,1,False,doom2)
        assert result['commits']==1 and result['sd_before']==doom2.stat().st_size
        assert other.read_bytes()==doom2.read_bytes()
        assert run('doom2-hit',3,0,False,doom2)['sd_before']==1536
        assert cached.read_bytes()==source
        cached.unlink()
        other.unlink()
        pair=run('pair-first',3,1,False)
        assert pair['commits']==2 and pair['sd_before']==len(source)+doom2.stat().st_size
        assert cached.read_bytes()==source and other.read_bytes()==doom2.read_bytes()
        assert run('pair-second',3,0,False)['sd_before']==3072
        other.unlink()
        assert run('pair-first',3,1,False)['commits']==1
        assert cached.read_bytes()==source and other.read_bytes()==doom2.read_bytes()
    run('detach',3,0)
    # A same-size stale copy must not silently win over the SD file.
    old = bytearray(source)
    old[-1] ^= 0x80
    cached.write_bytes(old)
    run('stale',3,1,False)
    assert cached.read_bytes()==source
    cached.write_bytes(b'old incomplete file')
    # A drive that keeps failing: every one of the three attempts is aborted, the old file stays.
    for mode in ('full','commit-fail','stop'):
        result = run(mode,5 if mode=='stop' else 4,1,mode!='stop')
        assert result['aborts']=={'full':3,'commit-fail':0,'stop':1}[mode] and not result['commits'], result
        assert cached.read_bytes()==b'old incomplete file'
    # A drive that fails once (board log 27.12.2026: no answer for 10 s): the second attempt installs.
    result = run('hiccup',3,1,False)
    assert result['aborts']==1 and result['commits']==1 and cached.read_bytes()==source, result
    print('PASS: USB cache install by DMA portions and by frames, hit, SD save/load, stale, decline, legacy, absent, removal, write/commit failure, retry after a write failure and stop')
