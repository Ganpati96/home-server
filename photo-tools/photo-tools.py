#!/usr/bin/env python3
"""photo-tools: video shrinking and weekly review albums for a home Immich server.

Commands (run as root on the server):
  photo-tools.py check                 test the API keys and the video encoder
  photo-tools.py shrink-test [--cleanup]
                                       make sample copies of 3 short videos at two
                                       quality levels in an album "Shrink test"
  photo-tools.py shrink [--dry-run] [--limit N]
                                       nightly job: replace big videos with smaller copies
  photo-tools.py review [--dry-run]    weekly job: fill the "Review: ..." albums

Nothing here permanently deletes anything. A replaced original goes to Immich's
trash, where it stays for Immich's trash period (30 days by default) and can be
restored from the Trash page.

Settings live in /etc/home-server/photo-tools.conf, API keys in
/etc/home-server/immich-keys.conf (one "name=KEY" line per Immich account).
"""
import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

import requests

CONF_FILE = "/etc/home-server/photo-tools.conf"
KEYS_FILE = "/etc/home-server/immich-keys.conf"
STATE_DIR = "/var/lib/home-server"
LOG_FILE = "/var/log/home-server/photo-tools.log"

DEFAULTS = {
    "IMMICH_URL": "http://127.0.0.1:2283/api",
    "IMMICH_DIR": "/srv/immich",
    # shrink
    "SHRINK_MIN_AGE_DAYS": "45",       # only videos uploaded at least this long ago
    "SHRINK_MIN_MBPS": "6",            # shrink when the video is above this bitrate ...
    "SHRINK_MAX_SHORT_SIDE": "1080",   # ... or taller than 1080p
    "SHRINK_TARGET_MBPS": "3",         # target video bitrate of the new copy
    "SHRINK_AUDIO_KBPS": "128",
    "SHRINK_MIN_SAVING": "0.30",       # keep the new copy only if it is 30% smaller
    "SHRINK_LIMIT_PER_RUN": "25",
    "SHRINK_MAX_MINUTES": "300",
    "SHRINK_SKIP_HDR": "yes",
    "KEEP_ALBUM": "Keep full quality",
    "TEST_ALBUM": "Shrink test",
    "TEST_LEVELS_MBPS": "2,4",
    # review
    "REVIEW_BLUR_ALBUM": "Review: Blurry or dark",
    "REVIEW_DOCS_ALBUM": "Review: Screenshots & documents",
    "BLUR_THRESHOLD": "40",            # lower = only very blurry photos
    "DARK_THRESHOLD": "18",            # mean brightness 0-255
    "SMART_RESULTS_PER_QUERY": "40",
}
SMART_QUERIES = [
    "a screenshot of a phone screen",
    "a photo of a printed document or form",
    "a shop receipt or bill",
    "a whiteboard or presentation slide",
    "a QR code or barcode",
]
SCREENSHOT_NAME = re.compile(r"(screenshot|screen_recording|screenrecord|^scr_|^capture)", re.I)

VIDEO_EXT_KEEP_MOV = {".mov"}


# ----------------------------------------------------------------- helpers
def log(msg):
    line = f"{dt.datetime.now().strftime('%Y-%m-%d %H:%M:%S')}  {msg}"
    print(line, flush=True)
    try:
        os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
        with open(LOG_FILE, "a") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def read_kv(path):
    out = {}
    if not os.path.exists(path):
        return out
    with open(path) as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip().strip('"').strip("'")
    return out


def load_conf():
    conf = dict(DEFAULTS)
    conf.update(read_kv(CONF_FILE))
    return conf


def load_keys():
    if not os.path.exists(KEYS_FILE):
        sys.exit(f"No key file at {KEYS_FILE}. Add one line per Immich account: name=APIKEY")
    if os.stat(KEYS_FILE).st_mode & 0o077:
        sys.exit(f"{KEYS_FILE} must be readable only by root: sudo chmod 600 {KEYS_FILE}")
    keys = {k: v for k, v in read_kv(KEYS_FILE).items() if v and not v.startswith("PASTE")}
    if not keys:
        sys.exit(f"{KEYS_FILE} has no API keys yet.")
    return keys


def load_state(name):
    path = os.path.join(STATE_DIR, name)
    if os.path.exists(path):
        with open(path) as fh:
            return json.load(fh)
    return {}


def save_state(name, data):
    os.makedirs(STATE_DIR, exist_ok=True)
    path = os.path.join(STATE_DIR, name)
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        json.dump(data, fh, indent=1)
    os.replace(tmp, path)


def iso(t):
    return t.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


class Immich:
    def __init__(self, base, key, name):
        self.base = base.rstrip("/")
        self.name = name
        self.s = requests.Session()
        self.s.headers.update({"x-api-key": key, "Accept": "application/json"})

    def req(self, method, path, **kw):
        kw.setdefault("timeout", 120)
        for attempt in range(3):
            try:
                r = self.s.request(method, self.base + path, **kw)
            except requests.RequestException as e:
                if attempt == 2:
                    raise
                log(f"[{self.name}] network error on {path}: {e}; retrying")
                time.sleep(5)
                continue
            if r.status_code >= 500 and attempt < 2:
                time.sleep(5)
                continue
            if r.status_code >= 400:
                raise RuntimeError(f"{method} {path} -> {r.status_code}: {r.text[:300]}")
            return r.json() if r.content and "json" in r.headers.get("content-type", "") else r
        raise RuntimeError(f"{method} {path} failed")

    def me(self):
        return self.req("GET", "/users/me")

    def search(self, body):
        """Yield all assets of a metadata search, page by page."""
        page = 1
        while page:
            b = dict(body, page=page, size=250)
            res = self.req("POST", "/search/metadata", json=b)["assets"]
            yield from res.get("items", [])
            nxt = res.get("nextPage")
            page = int(nxt) if nxt else None

    def smart(self, query, size, **extra):
        body = dict(query=query, size=size, page=1, type="IMAGE", **extra)
        return self.req("POST", "/search/smart", json=body)["assets"].get("items", [])

    def albums(self):
        return self.req("GET", "/albums")

    def album_by_name(self, name, create=False):
        for a in self.albums():
            if a["albumName"] == name:
                return a
        if create:
            return self.req("POST", "/albums", json={"albumName": name})
        return None

    def album_asset_ids(self, album_id):
        ids = set()
        for a in self.search({"albumIds": [album_id], "withDeleted": False}):
            ids.add(a["id"])
        return ids

    def add_to_album(self, album_id, ids):
        ids = list(ids)
        for i in range(0, len(ids), 500):
            self.req("PUT", f"/albums/{album_id}/assets", json={"ids": ids[i:i + 500]})

    def preview(self, asset_id):
        r = self.req("GET", f"/assets/{asset_id}/thumbnail", params={"size": "preview"}, timeout=60)
        return r.content

    def upload(self, path, asset, filename):
        with open(path, "rb") as fh:
            files = {"assetData": (filename, fh, "application/octet-stream")}
            data = {
                "fileCreatedAt": asset["fileCreatedAt"],
                "fileModifiedAt": asset["fileModifiedAt"],
                "filename": filename,
                "isFavorite": "true" if asset.get("isFavorite") else "false",
            }
            return self.req("POST", "/assets", files=files, data=data, timeout=1800)

    def copy(self, source_id, target_id):
        self.req("PUT", "/assets/copy", json={
            "sourceId": source_id, "targetId": target_id,
            "albums": True, "favorite": True, "sharedLinks": True, "sidecar": True, "stack": True,
        })

    def remove_from_album(self, album_id, ids):
        self.req("DELETE", f"/albums/{album_id}/assets", json={"ids": list(ids)})

    def trash(self, ids):
        self.req("DELETE", "/assets", json={"ids": list(ids), "force": False})

    def asset(self, asset_id):
        return self.req("GET", f"/assets/{asset_id}")


def host_path(conf, original_path):
    """Map Immich's container path (/data/...) to the file on this machine."""
    env = read_kv(os.path.join(conf["IMMICH_DIR"], ".env"))
    upload = env.get("UPLOAD_LOCATION", "./library")
    if not upload.startswith("/"):
        upload = os.path.normpath(os.path.join(conf["IMMICH_DIR"], upload))
    for prefix in ("/data/", "/usr/src/app/upload/"):
        if original_path.startswith(prefix):
            return os.path.join(upload, original_path[len(prefix):])
    return None


# ----------------------------------------------------------------- video
def ffprobe(path):
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-print_format", "json", "-show_format", "-show_streams", path],
        capture_output=True, text=True, check=True).stdout
    info = json.loads(out)
    v = next((s for s in info["streams"] if s.get("codec_type") == "video"), None)
    a = next((s for s in info["streams"] if s.get("codec_type") == "audio"), None)
    if not v:
        return None
    w, h = int(v.get("width", 0)), int(v.get("height", 0))
    rot = 0
    for sd in v.get("side_data_list", []) or []:
        if "rotation" in sd:
            rot = int(float(sd["rotation"]))
    if abs(rot) in (90, 270):
        w, h = h, w
    dur = float(info["format"].get("duration") or v.get("duration") or 0)
    size = int(info["format"].get("size") or os.path.getsize(path))
    return {
        "w": w, "h": h, "short": min(w, h), "duration": dur, "size": size,
        "mbps": (size * 8 / dur / 1e6) if dur else 0,
        "hdr": v.get("color_transfer") in ("smpte2084", "arib-std-b67"),
        "audio": a is not None, "codec": v.get("codec_name"),
    }


_ENCODER = None


def encoder():
    """'vaapi' when the Intel graphics can encode HEVC, otherwise 'x265' (CPU, slower)."""
    global _ENCODER
    if _ENCODER:
        return _ENCODER
    _ENCODER = "x265"
    if os.path.exists("/dev/dri/renderD128"):
        try:
            subprocess.run(
                ["ffmpeg", "-v", "error", "-vaapi_device", "/dev/dri/renderD128",
                 "-f", "lavfi", "-i", "testsrc=size=320x240:rate=30:duration=1",
                 "-vf", "format=nv12,hwupload", "-c:v", "hevc_vaapi", "-f", "null", "-"],
                check=True, capture_output=True, timeout=60)
            _ENCODER = "vaapi"
        except (subprocess.SubprocessError, OSError):
            pass
    return _ENCODER


def encode(src, dst, conf, mbps):
    """Re-encode to HEVC at about `mbps`, short side at most 1080, AAC audio, metadata kept."""
    short = int(conf["SHRINK_MAX_SHORT_SIDE"])
    scale = (f"scale=w='if(gt(iw,ih),-2,min({short},iw))':"
             f"h='if(gt(iw,ih),min({short},ih),-2)'")
    rate = f"{mbps}M"
    cap = f"{round(mbps * 1.5, 2)}M"
    buf = f"{round(mbps * 3, 2)}M"
    cmd = ["ffmpeg", "-y", "-v", "error", "-nostdin"]
    if encoder() == "vaapi":
        cmd += ["-vaapi_device", "/dev/dri/renderD128", "-i", src,
                "-vf", scale + ",format=nv12,hwupload",
                "-c:v", "hevc_vaapi", "-rc_mode", "VBR",
                "-b:v", rate, "-maxrate", cap, "-bufsize", buf]
    else:
        cmd += ["-i", src, "-vf", scale + ",format=yuv420p",
                "-c:v", "libx265", "-preset", "medium",
                "-b:v", rate, "-maxrate", cap, "-bufsize", buf,
                "-x265-params", "log-level=error"]
    cmd += ["-tag:v", "hvc1",
            "-map", "0:v:0", "-map", "0:a:0?",
            "-c:a", "aac", "-b:a", f"{conf['SHRINK_AUDIO_KBPS']}k",
            "-map_metadata", "0", "-movflags", "+faststart+use_metadata_tags", dst]
    subprocess.run(cmd, check=True, capture_output=True, timeout=4 * 3600)
    # Copy the camera's date, GPS and other tags. The picture is already turned
    # the right way up, so the rotation tag is reset to 0 afterwards.
    if shutil.which("exiftool"):
        subprocess.run(["exiftool", "-q", "-q", "-m", "-overwrite_original", "-api", "QuickTimeUTC",
                        "-TagsFromFile", src, "-all:all", "-Rotation=0", dst],
                       capture_output=True, timeout=600)


def check_output(orig, new):
    if not new:
        return "no video stream in the new file"
    if abs(orig["duration"] - new["duration"]) > 1.0:
        return f"length differs ({orig['duration']:.1f}s vs {new['duration']:.1f}s)"
    if orig["audio"] and not new["audio"]:
        return "sound is missing in the new file"
    if (orig["w"] > orig["h"]) != (new["w"] > new["h"]) and orig["w"] != orig["h"]:
        return "picture turned the wrong way"
    return None


def pick_videos(api, conf, older_than_days, need_short=None):
    """Videos that are worth shrinking, oldest uploads first."""
    keep = api.album_by_name(conf["KEEP_ALBUM"])
    keep_ids = api.album_asset_ids(keep["id"]) if keep else set()
    test = api.album_by_name(conf["TEST_ALBUM"])
    test_ids = api.album_asset_ids(test["id"]) if test else set()
    before = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=older_than_days)
    body = {"type": "VIDEO", "createdBefore": iso(before), "withExif": True,
            "withDeleted": False, "visibility": "timeline", "order": "asc"}
    for a in api.search(body):
        if a["id"] in keep_ids or a["id"] in test_ids or a.get("isTrashed") or a.get("libraryId"):
            continue
        path = host_path(conf, a.get("originalPath", ""))
        if not path or not os.path.exists(path):
            continue
        try:
            info = ffprobe(path)
        except (subprocess.SubprocessError, ValueError, OSError):
            continue
        if not info or info["duration"] < 2:
            continue
        if conf["SHRINK_SKIP_HDR"].lower() == "yes" and info["hdr"]:
            continue
        big = info["short"] > int(conf["SHRINK_MAX_SHORT_SIDE"]) or \
            info["mbps"] > float(conf["SHRINK_MIN_MBPS"])
        if not big:
            continue
        if need_short and not (need_short[0] <= info["duration"] <= need_short[1]):
            continue
        yield a, path, info


def human(n):
    return f"{n / 1e6:.1f} MB" if n < 1e9 else f"{n / 1e9:.2f} GB"


# ----------------------------------------------------------------- commands
def cmd_check(conf, keys, _args):
    ok = True
    for name, key in keys.items():
        api = Immich(conf["IMMICH_URL"], key, name)
        try:
            me = api.me()
            log(f"[{name}] key works: {me.get('name')} <{me.get('email')}>")
        except Exception as e:  # noqa: BLE001
            ok = False
            log(f"[{name}] key FAILED: {e}")
    log(f"video encoder: {encoder()} (vaapi = Intel graphics, x265 = CPU)")
    for tool in ("ffmpeg", "ffprobe", "exiftool"):
        log(f"{tool}: {'found' if shutil.which(tool) else 'MISSING'}")
    return 0 if ok else 1


def cmd_shrink_test(conf, keys, args):
    name, key = next(iter(keys.items()))
    api = Immich(conf["IMMICH_URL"], key, name)
    album = api.album_by_name(conf["TEST_ALBUM"], create=not args.cleanup)
    state = load_state("shrink-test.json")
    if args.cleanup:
        ids = state.get("uploaded", [])
        if ids:
            api.trash(ids)
            log(f"[{name}] moved {len(ids)} test copies to Immich's trash")
        if album and state.get("originals"):
            api.remove_from_album(album["id"], state["originals"])
            log(f"[{name}] took the originals out of '{conf['TEST_ALBUM']}' (they stay in your library)")
        save_state("shrink-test.json", {})
        return 0
    levels = [float(x) for x in conf["TEST_LEVELS_MBPS"].split(",")]
    picked = []
    for item in pick_videos(api, conf, older_than_days=0, need_short=(8, 90)):
        picked.append(item)
        if len(picked) == 3:
            break
    if not picked:
        log(f"[{name}] no short, large videos (8-90 seconds) found to test with")
        return 1
    uploaded, rows = [], []
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        for a, path, info in picked:
            row = [a["originalFileName"], human(info["size"]), f"{info['mbps']:.1f} Mbps",
                   f"{info['w']}x{info['h']}"]
            for mbps in levels:
                stem = os.path.splitext(a["originalFileName"])[0]
                fname = f"{stem} - TEST {mbps:g} Mbps.mp4"
                out = os.path.join(tmp, fname)
                t0 = time.time()
                encode(path, out, conf, mbps)
                new = ffprobe(out)
                res = api.upload(out, a, fname)
                uploaded.append(res["id"])
                row.append(f"{mbps:g} Mbps: {human(new['size'])} "
                           f"({100 - 100 * new['size'] / info['size']:.0f}% smaller, "
                           f"{time.time() - t0:.0f}s)")
            rows.append(row)
    api.add_to_album(album["id"], uploaded + [p[0]["id"] for p in picked])
    save_state("shrink-test.json", {"uploaded": uploaded, "originals": [p[0]["id"] for p in picked]})
    log(f"[{name}] album '{conf['TEST_ALBUM']}' now has {len(picked)} original(s) and their test copies:")
    for r in rows:
        log("   " + " | ".join(r))
    log("Compare them on the phone. Then run: photo-tools.py shrink-test --cleanup")
    return 0


def cmd_shrink(conf, keys, args):
    t_end = time.time() + 60 * float(conf["SHRINK_MAX_MINUTES"])
    limit = args.limit or int(conf["SHRINK_LIMIT_PER_RUN"])
    state = load_state("shrink-state.json")
    done = state.setdefault("done", {})
    saved_total = 0
    for name, key in keys.items():
        api = Immich(conf["IMMICH_URL"], key, name)
        count = 0
        for a, path, info in pick_videos(api, conf, float(conf["SHRINK_MIN_AGE_DAYS"])):
            if count >= limit or time.time() > t_end:
                break
            if a["id"] in done:
                continue
            if a["checksum"] in {d.get("checksum") for d in done.values()}:
                log(f"[{name}] {a['originalFileName']}: a phone sent the full-size original again "
                    "after it was shrunk; left as it is (see the README)")
                continue
            label = f"[{name}] {a['originalFileName']} ({human(info['size'])}, {info['mbps']:.1f} Mbps)"
            if args.dry_run:
                log(f"{label}: would shrink")
                count += 1
                continue
            ext = ".mov" if os.path.splitext(path)[1].lower() in VIDEO_EXT_KEEP_MOV else ".mp4"
            fname = os.path.splitext(a["originalFileName"])[0] + ext
            with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
                out = os.path.join(tmp, fname)
                try:
                    encode(path, out, conf, float(conf["SHRINK_TARGET_MBPS"]))
                    new = ffprobe(out)
                except (subprocess.SubprocessError, ValueError, OSError) as e:
                    log(f"{label}: encode failed, left as it is ({e})")
                    continue
                problem = check_output(info, new)
                if problem:
                    log(f"{label}: left as it is, {problem}")
                    continue
                if new["size"] > info["size"] * (1 - float(conf["SHRINK_MIN_SAVING"])):
                    log(f"{label}: left as it is, new copy only {human(new['size'])}")
                    done[a["id"]] = {"checksum": a["checksum"], "skipped": "small saving"}
                    continue
                res = api.upload(out, a, fname)
                if res.get("status") != "created":
                    log(f"{label}: upload answered {res.get('status')}, left as it is")
                    continue
                api.copy(a["id"], res["id"])
                api.trash([a["id"]])
                saved = info["size"] - new["size"]
                saved_total += saved
                done[a["id"]] = {"checksum": a["checksum"], "new_id": res["id"],
                                 "old": info["size"], "new": new["size"],
                                 "when": dt.datetime.now().isoformat(timespec="seconds")}
                save_state("shrink-state.json", state)
                count += 1
                log(f"{label}: now {human(new['size'])}; original in Immich's trash")
        log(f"[{name}] {count} video(s) {'would be ' if args.dry_run else ''}shrunk this run")
    save_state("shrink-state.json", state)
    if not args.dry_run:
        log(f"space saved this run: {human(saved_total)} (freed once Immich empties its trash)")
    return 0


def blur_and_brightness(jpeg_bytes):
    import cv2  # noqa: PLC0415
    import numpy as np  # noqa: PLC0415
    img = cv2.imdecode(np.frombuffer(jpeg_bytes, np.uint8), cv2.IMREAD_GRAYSCALE)
    if img is None:
        return None, None
    h, w = img.shape
    scale = 1000.0 / max(h, w)
    if scale < 1:
        img = cv2.resize(img, (int(w * scale), int(h * scale)), interpolation=cv2.INTER_AREA)
    return float(cv2.Laplacian(img, cv2.CV_64F).var()), float(img.mean())


def looks_like_screenshot(a):
    name = a.get("originalFileName", "")
    path = a.get("originalPath", "")
    if SCREENSHOT_NAME.search(name) or "/screenshots/" in path.lower():
        return True
    exif = a.get("exifInfo") or {}
    return name.lower().endswith(".png") and not exif.get("make")


def cmd_review(conf, keys, args):
    blur_t, dark_t = float(conf["BLUR_THRESHOLD"]), float(conf["DARK_THRESHOLD"])
    for name, key in keys.items():
        api = Immich(conf["IMMICH_URL"], key, name)
        st_name = f"review-{re.sub(r'[^A-Za-z0-9_-]', '_', name)}.json"
        state = load_state(st_name)
        seen = set(state.get("added", []))
        since = state.get("last_run")
        started = iso(dt.datetime.now(dt.timezone.utc))
        body = {"type": "IMAGE", "withExif": True, "withDeleted": False, "visibility": "timeline"}
        if since:
            body["createdAfter"] = since
        blurry, docs, checked = set(), set(), 0
        for a in api.search(body):
            if a["id"] in seen:
                continue
            checked += 1
            if looks_like_screenshot(a):
                docs.add(a["id"])
                continue
            try:
                var, mean = blur_and_brightness(api.preview(a["id"]))
            except Exception as e:  # noqa: BLE001
                log(f"[{name}] could not read preview of {a['originalFileName']}: {e}")
                continue
            if var is not None and (var < blur_t or mean < dark_t):
                blurry.add(a["id"])
        extra = {"createdAfter": since} if since else {}
        for q in SMART_QUERIES:
            for a in api.smart(q, int(conf["SMART_RESULTS_PER_QUERY"]), **extra):
                if a["id"] not in seen and a["id"] not in blurry:
                    docs.add(a["id"])
        log(f"[{name}] checked {checked} new photos: {len(blurry)} blurry or dark, "
            f"{len(docs)} screenshots or documents")
        if not args.dry_run:
            if blurry:
                api.add_to_album(api.album_by_name(conf["REVIEW_BLUR_ALBUM"], create=True)["id"], blurry)
            if docs:
                api.add_to_album(api.album_by_name(conf["REVIEW_DOCS_ALBUM"], create=True)["id"], docs)
            state["added"] = sorted(seen | blurry | docs)
            state["last_run"] = started
            save_state(st_name, state)
    log("Near-identical photos: use Immich's own Utilities > Duplicates page.")
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check")
    t = sub.add_parser("shrink-test")
    t.add_argument("--cleanup", action="store_true")
    s = sub.add_parser("shrink")
    s.add_argument("--dry-run", action="store_true")
    s.add_argument("--limit", type=int)
    r = sub.add_parser("review")
    r.add_argument("--dry-run", action="store_true")
    args = p.parse_args()
    conf, keys = load_conf(), load_keys()
    fn = {"check": cmd_check, "shrink-test": cmd_shrink_test,
          "shrink": cmd_shrink, "review": cmd_review}[args.cmd]
    sys.exit(fn(conf, keys, args))


if __name__ == "__main__":
    main()
