"""Check SQLite DDL and optionally read-only CloudKit schema exports."""
from pathlib import Path
import re
import sqlite3
import sys
import textwrap

root = Path(__file__).resolve().parents[1]


def cloud(file):
    types = {}
    for name, body in re.findall(r'RECORD TYPE (\w+) \((.*?)\);', Path(file).read_text(), re.S):
        if name == "Users":
            continue
        types[name] = {}
        for column in body.split(','):
            key, *parts = column.split()
            if not key.startswith('"___'):
                types[name][key] = ' '.join(parts)
    return types


schema = cloud(root / 'CloudKit/schema.ckdb')
assert len(schema) == 8
for export in sys.argv[1:]:
    assert cloud(export) == schema, f"CloudKit schema differs: {export}"
source = (root / 'VoiceMinutes/Stores/DatabaseSchema.swift').read_text()
ddl = textwrap.dedent(source.split('static let ddl = """')[1].split('"""')[0])
db = sqlite3.connect(':memory:')
db.executescript(ddl)
reference = sqlite3.connect(':memory:')
reference.executescript((root / 'CloudKit/SQLite-schema.sql').read_text())
sql = "SELECT name,sql FROM sqlite_schema ORDER BY name"
assert db.execute(sql).fetchall() == reference.execute(sql).fetchall()
assert reference.execute('PRAGMA user_version').fetchone()[0] == 3
types = {'STRING': 'TEXT', 'ENCRYPTED STRING': 'TEXT', 'INT64': 'INTEGER', 'DOUBLE': 'REAL',
         'TIMESTAMP': 'REAL', 'ASSET': 'TEXT', 'REFERENCE': 'TEXT'}
for name, columns in schema.items():
    local = {r[1]: r[2] for r in db.execute(f'PRAGMA table_info("{name}")')}
    assert local == dict(recordName='TEXT', **{k: types[v] for k, v in columns.items()}), name
    refs = {r[3] for r in db.execute(f'PRAGMA foreign_key_list("{name}")')}
    assert refs == {k for k, v in columns.items() if v == 'REFERENCE'} | ({'meetingID'} if name == 'Recording' else set())
print("SQLite DDL and CloudKit types, field names and references match")
