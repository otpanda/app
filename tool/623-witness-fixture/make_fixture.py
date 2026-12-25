#!/usr/bin/env python3
"""Standalone fixture generator. Run outside the app with pinned Linux SQLCipher."""
import ctypes as c
import hashlib
import pathlib
import sys

so, out = map(pathlib.Path, sys.argv[1:3])
assert hashlib.sha256(so.read_bytes()).hexdigest() == '9ea16e58c14835f28936e04f239d4da2566e67b7d2f13fb6cb7e8adab662c98c'
assert not out.exists()
sql = c.CDLL(str(so.resolve()))
sql.sqlite3_open_v2.argtypes = [c.c_char_p, c.POINTER(c.c_void_p), c.c_int, c.c_char_p]
sql.sqlite3_exec.argtypes = [c.c_void_p, c.c_char_p, c.c_void_p, c.c_void_p, c.c_void_p]
sql.sqlite3_close_v2.argtypes = [c.c_void_p]
db = c.c_void_p()
assert sql.sqlite3_open_v2(str(out).encode(), c.byref(db), 6, b'unix') == 0
try:
    key = '07' * 32
    batch = f'''PRAGMA key = "x'{key}'";
PRAGMA journal_mode=DELETE;
BEGIN IMMEDIATE;
CREATE TABLE workspace_scope (one INTEGER PRIMARY KEY CHECK(one=1), owner TEXT NOT NULL, install TEXT NOT NULL, epoch INTEGER NOT NULL);
INSERT INTO workspace_scope VALUES(1,'fixture-owner-623','fixture-install-623',3);
CREATE TABLE workspace_records (kind TEXT NOT NULL, id TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(kind,id)) WITHOUT ROWID;
PRAGMA user_version=1;
COMMIT;'''
    assert sql.sqlite3_exec(db, batch.encode(), None, None, None) == 0
finally:
    assert sql.sqlite3_close_v2(db) == 0
assert out.stat().st_size > 4096 and not out.read_bytes().startswith(b'SQLite format 3\0')
print(hashlib.sha256(out.read_bytes()).hexdigest())
