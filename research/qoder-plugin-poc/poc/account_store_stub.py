#!/usr/bin/python3 -I
# Local QA command stand-in, mounted only in a private namespace. Synthetic data only.
import os, pathlib, sys

args = sys.argv[1:]
assert 'BAOCODE_QA_SENTINEL' not in os.environ
assert args[0] in ('store', 'lookup', 'clear')
assert args[-1] in ('qoder', 'qoder-cn')
assert not any('fixture-' in s for s in args)
base = pathlib.Path('/root/qa-accounts.EZ89WIux/records')
assert base.exists()
record = base / args[-1]
if args[0] == 'store':
    raw = sys.stdin.buffer.read()
    assert 0 < len(raw) <= 65536 and b'fixture-' in raw
    if raw == b'fixture-fail':
        print('fixture-fail', file=sys.stderr)
        sys.exit(2)
    record.write_bytes(raw)
elif not record.exists():
    sys.exit(1)
elif args[0] == 'lookup':
    sys.stdout.buffer.write(record.read_bytes())
else:
    record.unlink()
