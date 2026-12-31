"""Build and inspect the Windows self-extracting installer without executing it."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def find_cab(pe):
    """Locate the self-extractor's embedded cabinet by validating its header."""
    assert pe.startswith(b'MZ'), 'Installer is not a Windows executable'
    pos = 0
    candidates = []
    while (pos := pe.find(b'MSCF', pos)) != -1:
        if pos + 36 <= len(pe):
            size, file_offset = struct.unpack_from('<I4xI', pe, pos + 8)
            minor, major, folders, count, flags = struct.unpack_from('<BBHHH', pe, pos + 24)
            # IExpress writes a cabinet containing our three launcher files.
            if (
                major == 1 and minor == 3 and count == 3 and folders > 0
                and 36 <= file_offset < size and pos + size <= len(pe)
                and flags == 0
            ):
                candidates.append(pe[pos:pos + size])
        pos += 4
    assert len(candidates) == 1, f'Expected one embedded cabinet, found {len(candidates)}'
    return candidates[0]


def main():
    assert sys.platform == 'win32', 'IExpress check must run on Windows'
    parser = argparse.ArgumentParser()
    parser.add_argument('--output-dir', type=Path)
    parser.add_argument('--smoke-dir', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='kmcc-iexpress-test-') as tmp:
        root = Path(tmp)
        out = args.output_dir or (root / 'output')
        subprocess.run(
            [sys.executable, str(ROOT / 'tools' / 'build.py'), '--output-dir', str(out)],
            check=True, timeout=150,
        )
        assert {p.suffix for p in out.iterdir()} == {'.bat', '.zip', '.exe'}
        exe = next(out.glob('*.exe'))
        sys.path.insert(0, str(ROOT/'tools'))
        from brand_exe import verify_icon
        verify_icon(exe, ROOT/'src'/'brand.ico')
        cabinet = root / 'embedded.cab'
        cabinet.write_bytes(find_cab(exe.read_bytes()))
        unpack = root / 'unpack'
        unpack.mkdir()
        # Only read/extract the archive. Never run the generated EXE or its scripts.
        subprocess.run(['expand.exe', '-F:*', str(cabinet), str(unpack)], check=True, timeout=30)
        assert {p.name for p in unpack.iterdir()} == {'payload.dat', 'run.ps1', 'invis.vbs'}
        launcher = (unpack / 'run.ps1').read_text(encoding='utf-8-sig')
        assert 'schtasks.exe /End' not in launcher and 'Stop-Process' not in launcher
        assert '__campus_unpack' not in launcher, 'Shared temporary path returned'
        payload = json.loads((unpack / 'payload.dat').read_text(encoding='ascii'))
        expected = {
            'campus-autologin.ps1', 'setup-task.ps1', 'uninstall.ps1',
            'elevate.ps1', 'install-admin.bat', 'ui-wizard.ps1', 'toast.ps1',
            '使用说明.txt', 'config.json', 'security-helpers.ps1', 'client-helpers.ps1', 'client-glass.ps1', 'brand.png', 'brand.ico', 'notification-helpers.ps1', 'webpay_yanglin.png', 'webpay_haiyuan.png', 'startup-notifier.exe',
        }
        assert set(payload) == expected
        for name, encoded in payload.items():
            data = base64.b64decode(encoded, validate=True)
            if name == 'config.json':
                cfg = json.loads(data)
                assert [cfg[key] for key in ('Account', 'Password', 'PortalUrl')] == ['', '', '']
            elif name == 'startup-notifier.exe':
                assert data.startswith(b'MZ')
                notice=root/'verified-user-session-notifier.exe';notice.write_bytes(data)
                subprocess.run([str(notice),'--self-test'],check=True,timeout=25)
            else:
                assert data == (ROOT / 'src' / name).read_bytes(), name
        if args.smoke_dir:
            args.smoke_dir.mkdir(parents=True, exist_ok=False)
            for name, encoded in payload.items():
                (args.smoke_dir / name).write_bytes(base64.b64decode(encoded, validate=True))
        if args.output_dir:
            digest = hashlib.sha256(exe.read_bytes()).hexdigest()
            (out / 'EXE-SHA256.txt').write_text(digest+'  '+exe.name+'\n', encoding='utf-8')
        print('Real IExpress EXE built, embedded CAB extracted; all source bytes and blank config verified.')


if __name__ == '__main__':
    main()
