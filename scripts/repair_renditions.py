#!/usr/bin/env python3
"""Backfill missing photo renditions server-side.

A photo with no thumb or feed rendition falls back to its full master EVERYWHERE it renders, on
every view, forever: a grid cell that should cost ~80kB costs ~1.25MB. Renditions are uploaded
after the photo row exists, with two retries three seconds apart, so a kill, a background, or a
dropout loses them for good, and the app's own opportunistic repair only reaches photos their
owner looks at again on a healthy connection. This closes the rest from the server side, and
since 2026-09-13 runs nightly inside .github/workflows/nightly-numbers.yml (49 photos across 12
people had piled up in three weeks before that).

Per photo missing either rendition and older than an hour (younger ones may still be mid-upload):
  1. If an object already exists at the deterministic path (the row patch was lost, not the
     upload), just patch the column.
  2. Otherwise download the master, resize with Lanczos to the app's exact spec
     (thumb 500px long edge JPEG q80, feed 1400px q79), upload, patch.
  3. A row whose master does not exist either is reported as NO MASTER and left alone; that is
     a blank frame nothing can rebuild, and deleting a row is the owner's call.
Only ever fills NULL columns and never overwrites an existing object: rerunning is a no-op.

Afterwards it raises its own ops alert (a push to the owner), but only when something needs a
person: a photo it could not fix, or so many photos at once that a build is probably losing
uploads (MANY). A handful fixed cleanly is routine, from people closing the app mid-upload, and
stays in the log. The numbers job used to alert on the raw count BEFORE this ran, so every
night read as broken even when everything was fixed minutes later.

Run:  FLIM_SERVICE_KEY=... .venv/bin/python scripts/repair_renditions.py [--dry-run]
(locally, `source ~/.claude/flim-r2-watch.env` provides the key; CI has it as a secret)
"""
import io
import json
import os
import re
import sys
import urllib.request
import urllib.error
from PIL import Image, ImageOps

REF = "wxvwamwrjlrvqmuaafjv"
KEY = os.environ["FLIM_SERVICE_KEY"]
SPECS = {"thumb": (500, 80), "feed": (1400, 79)}
DRY = "--dry-run" in sys.argv
MANY = 10   # photos needing repair in one night that is worth a look even if all are fixed
REST = f"https://{REF}.supabase.co/rest/v1"
STORE = f"https://{REF}.supabase.co/storage/v1/object"
AUTH = {"Authorization": f"Bearer {KEY}", "apikey": KEY}

def rest(method: str, path: str, body=None, prefer=None):
    headers = dict(AUTH, **{"Content-Type": "application/json"})
    if prefer:
        headers["Prefer"] = prefer
    req = urllib.request.Request(f"{REST}/{path}", data=json.dumps(body).encode() if body is not None else None,
                                 headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=60) as r:
        raw = r.read()
        return json.loads(raw) if raw else None

def storage(method: str, path: str, data=None, content_type=None):
    headers = dict(AUTH)
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(f"{STORE}/photos/{path}", data=data, headers=headers, method=method)
    return urllib.request.urlopen(req, timeout=120)

def exists(path: str) -> bool:
    try:
        storage("HEAD", path).close()
        return True
    except urllib.error.HTTPError:
        return False

def download(path: str) -> bytes:
    with storage("GET", path) as r:
        return r.read()

def make_rendition(master: bytes, long_edge: int, quality: int) -> bytes:
    img = ImageOps.exif_transpose(Image.open(io.BytesIO(master))).convert("RGB")
    w, h = img.size
    scale = long_edge / max(w, h)
    if scale < 1:
        img = img.resize((round(w * scale), round(h * scale)), Image.LANCZOS)
    out = io.BytesIO()
    img.save(out, "JPEG", quality=quality)
    return out.getvalue()

# Its output lands in a public Actions log, so a photo is named by the first 8 characters of its
# id (enough for `WHERE id::text LIKE 'abcd1234%'`), never by its <user id>/<photo id> path.
UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


def short(photo_id):
    return str(photo_id)[:8]


def alert_detail(needed: int, failed_photos: int, no_master: int):
    """The ops alert text for one run, or None when nothing needs the owner."""
    if not failed_photos and not no_master and needed < MANY:
        return None
    fixed = needed - failed_photos - no_master
    noun = "photo was" if needed == 1 else "photos were"
    parts = [f"Renditions: {needed} {noun} missing their smaller copies, {fixed} fixed tonight."]
    if failed_photos:
        parts.append(f"{failed_photos} failed to rebuild and will be retried tomorrow night.")
    if no_master:
        verb = "has" if no_master == 1 else "have"
        parts.append(f"{no_master} {verb} no original at all: they show blank and cannot be rebuilt, "
                     "and deleting them is the owner's call (see the run log for their ids).")
    if needed >= MANY:
        parts.append(f"{MANY} or more in one night can mean a build is losing uploads.")
    return " ".join(parts)


def raise_alert(detail: str):
    rest("POST", "rpc/raise_ops_alert", {"p_source": "rendition repair", "p_detail": detail})


if "--self-test" in sys.argv:
    assert alert_detail(0, 0, 0) is None
    assert alert_detail(2, 0, 0) is None
    assert alert_detail(1, 1, 0) == ("Renditions: 1 photo was missing their smaller copies, 0 fixed "
                                     "tonight. 1 failed to rebuild and will be retried tomorrow night.")
    assert "2 have no original" in alert_detail(3, 0, 2) and "1 fixed" in alert_detail(3, 0, 2)
    assert alert_detail(12, 0, 0).endswith("can mean a build is losing uploads.")
    assert "12 fixed" in alert_detail(12, 0, 0)
    print("self-test ok")
    sys.exit(0)

import datetime
import urllib.parse
cutoff = urllib.parse.quote((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=1)).isoformat())
rows = rest("GET", "photos?select=id,user_id,storage_path,thumb_path,feed_path"
                   f"&or=(thumb_path.is.null,feed_path.is.null)&taken_at=lt.{cutoff}&order=taken_at")

print(f"{len(rows)} photos need repair{' (dry run)' if DRY else ''}")

patched = uploaded = adopted = failed = 0
failed_ids = set()
no_master = []
for row in rows:
    pid = row["id"].lower()
    uid = row["user_id"].lower()
    updates = {}
    if not exists(row["storage_path"]):
        no_master.append(row["id"])
        print(f"  NO MASTER photo {short(pid)}")
        continue
    for kind in ("thumb", "feed"):
        if row[f"{kind}_path"] is not None:
            continue
        target = f"{uid}/{pid}_{kind}.jpg"
        try:
            if exists(target):
                updates[f"{kind}_path"] = target      # orphaned object: adopt it
                adopted += 1
                continue
            if DRY:
                print(f"  would build {kind} for photo {short(pid)}")
                continue
            long_edge, quality = SPECS[kind]
            master = download(row["storage_path"])
            data = make_rendition(master, long_edge, quality)
            storage("POST", target, data=data, content_type="image/jpeg").close()
            updates[f"{kind}_path"] = target
            uploaded += 1
        except Exception as e:
            print(f"  FAILED {kind} for photo {short(pid)}: {UUID.sub('<id>', str(e))}")
            failed += 1
            failed_ids.add(pid)
    if updates and not DRY:
        conds = "&".join(f"{k}=is.null" for k in updates)   # never clobber a concurrent repair
        rest("PATCH", f"photos?id=eq.{row['id']}&{conds}", updates, prefer="return=minimal")
        patched += 1

print(f"done: {patched} rows patched, {uploaded} renditions built, {adopted} orphans adopted, "
      f"{failed} failures, {len(no_master)} with no master")
detail = None if DRY else alert_detail(len(rows), len(failed_ids), len(no_master))
if detail:
    print(f"alert: {detail}")
    raise_alert(detail)   # if this raises, the run goes red and the workflow's failure push fires

