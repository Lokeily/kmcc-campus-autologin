"""Build and inspect the Windows self-extracting installer without executing it."""
import base64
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
    with tempfile.TemporaryDirectory(prefix='kmcc-iexpress-test-') as tmp:
        root = Path(tmp)
        out = root / 'output'
        subprocess.run(
            [sys.executable, str(ROOT / 'tools' / 'build.py'), '--output-dir', str(out)],
            check=True, timeout=150,
        )
        assert {p.suffix for p in out.iterdir()} == {'.bat', '.zip', '.exe'}
        exe = next(out.glob('*.exe'))
        cabinet = root / 'embedded.cab'
        cabinet.write_bytes(find_cab(exe.read_bytes()))
        unpack = root / 'unpack'
        unpack.mkdir()
        # Only read/extract the archive. Never run the generated EXE or its scripts.
        subprocess.run(['expand.exe', '-F:*', str(cabinet), str(unpack)], check=True, timeout=30)
        assert {p.name for p in unpack.iterdir()} == {'payload.dat', 'run.ps1', 'invis.vbs'}
        payload = json.loads((unpack / 'payload.dat').read_text(encoding='ascii'))
        expected = {
            'campus-autologin.ps1', 'setup-task.ps1', 'uninstall.ps1',
            'elevate.ps1', 'install-admin.bat', 'ui-wizard.ps1', 'toast.ps1',
            '使用说明.txt', 'config.json', 'security-helpers.ps1',
        }
        assert set(payload) == expected
        for name, encoded in payload.items():
            data = base64.b64decode(encoded, validate=True)
            if name == 'config.json':
                cfg = json.loads(data)
                assert [cfg[key] for key in ('Account', 'Password', 'PortalUrl')] == ['', '', '']
            else:
                assert data == (ROOT / 'src' / name).read_bytes(), name
        print('Real IExpress EXE built, embedded CAB extracted; all source bytes and blank config verified.')


if __name__ == '__main__':
    main()
