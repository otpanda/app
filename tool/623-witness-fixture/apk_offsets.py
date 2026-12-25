#!/usr/bin/env python3
import hashlib
from pathlib import Path
import struct
import sys
from zipfile import ZIP_STORED, ZipFile

path = Path(sys.argv[1])
with path.open('rb') as raw, ZipFile(path) as apk:
    selected = []
    for info in apk.infolist():
        if info.filename.endswith('/libsqlcipher.so'):
            selected.append(info)
    assert len(selected) == 1, selected
    info = selected[0]
    assert info.filename == 'lib/x86_64/libsqlcipher.so' and info.compress_type == ZIP_STORED
    raw.seek(info.header_offset)
    local = raw.read(30)
    assert local.startswith(b'PK\x03\x04')
    name, padding = struct.unpack_from('<HH', local, 26)
    offset = info.header_offset + 30 + name + padding
    assert offset % 16384 == 0 and offset >= 16384
    payload = apk.read(info)
    assert hashlib.sha256(payload).hexdigest() == sys.argv[2]
    assert payload[:6] == b'\x7fELF\x02\x01'
    phoff = struct.unpack_from('<Q', payload, 32)[0]
    phentsize, phnum = struct.unpack_from('<HH', payload, 54)
    assert phentsize == 56 and 1 <= phnum <= 32
    count = 0
    for k in range(phnum):
        p_type, _, file_offset, vaddr, _, _, _, page = struct.unpack_from('<II6Q', payload, phoff + k * phentsize)
        if p_type == 1:
            assert page >= 16384 and file_offset % page == vaddr % page
            count += 1
    assert count > 0
    print(offset)
