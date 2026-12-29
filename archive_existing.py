#!/usr/bin/env python3
"""Reconcile old Kindle downloads against Calibre's reversible book trash."""
import argparse
from collections import defaultdict
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import xml.etree.ElementTree as ET
import zipfile

UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", re.I)
FORMATS = {"epub", "mobi", "azw", "azw3", "pdf", "cbz", "cbr", "fb2", "rtf", "txt"}
SERVER = r'''
import hashlib,json,pathlib,sqlite3,sys,xml.etree.ElementTree as E
p=pathlib.Path(sys.argv[1]); c=sqlite3.connect((p/'metadata.db').as_uri()+'?mode=ro',uri=True)
c.execute('BEGIN'); live=c.execute('select id,uuid,title from books').fetchall()
def digest(f):
 with f.open('rb') as src: return hashlib.file_digest(src,'sha256').hexdigest()
other=[digest(p/d/(n+'.'+f.lower())) for d,f,n in c.execute("select b.path,d.format,d.name from books b join data d on d.book=b.id where d.format<>'EPUB'") if (p/d/(n+'.'+f.lower())).is_file()]
trash=[]
for f in (p/'.caltrash'/'b').glob('*/metadata.opf'):
 if not f.parent.name.isdigit(): continue
 try:
  md=E.parse(f).find('./{*}metadata'); ids=[e.text for e in md.findall('./{*}identifier') if e.text]
  digests=[digest(fp) for fp in f.parent.iterdir() if fp.is_file() and fp.suffix.lower() in {'.mobi','.azw','.azw3','.pdf','.cbz','.cbr','.fb2','.rtf','.txt'}]
  trash.append((int(f.parent.name),ids,md.findtext('./{*}title'),digests))
 except (OSError,E.ParseError,AttributeError): pass
print(json.dumps([live,other,trash]))
'''


def epub_ids(path):
    try:
        with zipfile.ZipFile(path) as z:
            opf = ET.fromstring(z.read("META-INF/container.xml")).find(".//{*}rootfile").get("full-path")
            md = ET.fromstring(z.read(opf)).find("./{*}metadata")
            return {u.lower() for e in md.findall("./{*}identifier") for u in UUID.findall(e.text or "")}
    except (OSError, ET.ParseError, zipfile.BadZipFile, AttributeError, KeyError):
        return set()


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def plan(books, trash_dir, host, library):
    live, live_hashes, deleted = json.loads(subprocess.check_output(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", host, "python3 - " + shlex.quote(library)],
        input=SERVER, text=True, timeout=30))
    live_uuids = {u.lower() for _, u, _ in live if u}
    live_hashes = set(live_hashes)
    trash_uuids, trash_hashes = defaultdict(set), defaultdict(set)
    for i, values, title, hashes in deleted:
        uuids = {u.lower() for value in values for u in UUID.findall(value)} - live_uuids
        if len(uuids) != 1:
            continue
        uuid = next(iter(uuids))
        for h in set(hashes) - live_hashes:
            trash_hashes[h].add((i, uuid, title))
        trash_uuids[uuid].add((i, uuid, title))
    moves = []
    for file in sorted(books.iterdir()):
        suffix = file.suffix.lower().lstrip(".")
        if file.is_symlink() or not file.is_file() or suffix not in FORMATS:
            continue
        if suffix == "epub":
            ids = epub_ids(file)
            if ids & live_uuids:
                continue
            matches = {hit for uuid in ids for hit in trash_uuids.get(uuid, ())}
        else:
            matches = trash_hashes.get(digest(file), set())
        if len(matches) == 1:
            local_id, uuid, title = next(iter(matches))
            moves.append((file, trash_dir / uuid / file.name, local_id, title))
    return moves


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--mount", type=Path, required=True, help="Mounted Kindle drive")
    p.add_argument("--host", required=True, help="SSH host with access to the Calibre library")
    p.add_argument("--library", required=True, help="Absolute library path on that host")
    p.add_argument("--apply", type=int, metavar="EXPECTED_COUNT", help="Move exactly this many verified files")
    args = p.parse_args()
    mount = args.mount.resolve()
    books, trash_dir = mount / "Books", mount / ".shelfsync-trash"
    if not mount.is_mount() or not books.is_dir() or books.is_symlink() or trash_dir.is_symlink():
        raise SystemExit("Expected mounted Kindle and real Books/trash paths")
    if not args.library.startswith("/"):
        p.error("--library must be an absolute path on the SSH host")
    moves = plan(books, trash_dir, args.host, args.library)
    for source, _, i, title in moves:
        print(f"{i}: {title} ({source.name})")
    print(f"Verified Kindle files: {len(moves)}")
    if args.apply is None:
        return
    if args.apply != len(moves):
        raise SystemExit("Plan changed; no files moved")
    if not moves:
        return
    for source, target, _, _ in moves:
        if target.exists() or target.is_symlink() or target.parent.is_symlink():
            raise SystemExit(f"Trash destination is already in use: {target}")
        if not source.is_file() or source.is_symlink():
            raise SystemExit(f"Source changed: {source}")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    manifest = trash_dir / f"migration-{stamp}.jsonl"
    trash_dir.mkdir(exist_ok=True)
    with manifest.open("x", encoding="utf-8") as log:
        for source, target, i, title in moves:
            target.parent.mkdir(exist_ok=True)
            source.rename(target)
            print(json.dumps({"book_id": i, "title": title, "original": str(source.relative_to(mount)),
                              "trash": str(target.relative_to(mount))}, ensure_ascii=False), file=log, flush=True)
    if not all(not source.exists() and target.is_file() for source, target, _, _ in moves):
        raise SystemExit("Move verification failed; inspect the migration log")
    print(f"Archived: {len(moves)}. Log: {manifest}")


if __name__ == "__main__":
    main()
