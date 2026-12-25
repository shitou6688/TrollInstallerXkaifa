#!/usr/bin/env python3
"""Build KernelIndex.plist at CI time.

For every supported <model>|<build> pair, resolve the firmware URL and the
exact byte range of kernelcache inside the IPSW (ZIP central directory only,
no payload download). The app then needs a single HTTP Range request against
the Apple CDN instead of querying api.appledb.dev at runtime, which is
unreliable from mainland China.
"""
import json
import os
import plistlib
import re
import struct
import sys
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone

UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15"
DEVICES_API = "https://api.ipsw.me/v4/devices"
DEVICE_API = "https://api.ipsw.me/v4/device/{device}?type=ipsw"
MIN_ENTRIES = 500


def log(msg):
    print(f"[kernel-index] {msg}", flush=True)


def get_json(url, timeout=45):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def version_tuple(v):
    nums = [int(x) for x in re.findall(r"\d+", v)[:3]]
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums[:3])


def in_range(version):
    # Device.swift: 14.0-16.6.1, plus 15.7.2-15.9.9 for non-arm64e.
    v = version_tuple(version)
    return (14, 0, 0) <= v <= (16, 6, 1) or (15, 7, 2) <= v <= (15, 9, 9)


class RemoteZip:
    def __init__(self, url, timeout=30):
        self.url = url
        self.timeout = timeout
        self.size = self._size()
        self._entries = None

    def _range(self, start, length):
        req = urllib.request.Request(self.url, headers={
            "User-Agent": UA,
            "Range": f"bytes={start}-{start + length - 1}",
            "Accept-Encoding": "identity",
        })
        with urllib.request.urlopen(req, timeout=self.timeout) as r:
            if r.status != 206:
                raise RuntimeError(f"expected 206, got {r.status}")
            data = r.read()
        if len(data) != length:
            raise RuntimeError(f"short range read {len(data)} != {length}")
        return data

    def _size(self):
        req = urllib.request.Request(self.url, headers={
            "User-Agent": UA, "Range": "bytes=0-0",
            "Accept-Encoding": "identity",
        })
        with urllib.request.urlopen(req, timeout=self.timeout) as r:
            cr = r.headers.get("Content-Range", "")
        return int(cr.rsplit("/", 1)[1])

    def entries(self):
        if self._entries is not None:
            return self._entries
        tail_len = min(self.size, 66000)
        tail = self._range(self.size - tail_len, tail_len)
        eocd = tail.rfind(b"PK\x05\x06")
        if eocd < 0:
            raise RuntimeError("EOCD not found")
        _, _, _, _, count, cd_size, cd_offset, _ = struct.unpack(
            "<IHHHHIIH", tail[eocd:eocd + 22])
        if count == 0xFFFF or cd_offset == 0xFFFFFFFF:
            loc = tail.rfind(b"PK\x06\x07")
            if loc < 0:
                raise RuntimeError("ZIP64 locator missing")
            z64_offset = struct.unpack("<IQI", tail[loc + 4:loc + 20])[1]
            z64 = self._range(z64_offset, 56)
            count = struct.unpack("<Q", z64[32:40])[0]
            cd_size = struct.unpack("<Q", z64[40:48])[0]
            cd_offset = struct.unpack("<Q", z64[48:56])[0]
        cd = self._range(cd_offset, cd_size)
        entries = {}
        pos = 0
        for _ in range(count):
            if cd[pos:pos + 4] != b"PK\x01\x02":
                break
            fields = struct.unpack("<IHHHHHHIIIHHHHHII", cd[pos:pos + 46])
            method, crc, comp, uncomp = fields[4], fields[7], fields[8], fields[9]
            nlen, elen, clen = fields[10], fields[11], fields[12]
            local_offset = fields[16]
            name = cd[pos + 46:pos + 46 + nlen].decode("utf-8", "replace")
            extra = cd[pos + 46 + nlen:pos + 46 + nlen + elen]
            if comp == 0xFFFFFFFF or uncomp == 0xFFFFFFFF or local_offset == 0xFFFFFFFF:
                ep = 0
                while ep + 4 <= len(extra):
                    tag, size = struct.unpack("<HH", extra[ep:ep + 4])
                    if tag == 0x0001:
                        vals = struct.unpack(
                            "<" + "Q" * (size // 8), extra[ep + 4:ep + 4 + size])
                        idx = 0
                        if uncomp == 0xFFFFFFFF:
                            uncomp = vals[idx]; idx += 1
                        if comp == 0xFFFFFFFF:
                            comp = vals[idx]; idx += 1
                        if local_offset == 0xFFFFFFFF:
                            local_offset = vals[idx]
                    ep += 4 + size
            entries[name] = {
                "method": method, "crc": crc, "compressed": comp,
                "uncompressed": uncomp, "local_offset": local_offset,
            }
            pos += 46 + nlen + elen + clen
        self._entries = entries
        return entries

    def data_offset(self, entry):
        header = self._range(entry["local_offset"], 30)
        nlen, elen = struct.unpack("<HH", header[26:30])
        return entry["local_offset"] + 30 + nlen + elen

    def read_member(self, name):
        import zlib
        e = self.entries()[name]
        raw = self._range(self.data_offset(e), e["compressed"])
        if e["method"] == 8:
            return zlib.decompress(raw, -15)
        return raw


def kernel_entry(url, model, boardconfigs):
    rz = RemoteZip(url)
    entries = rz.entries()
    manifest_name = next(
        (n for n in entries if n.lower().endswith("buildmanifest.plist")), None)
    if not manifest_name:
        raise RuntimeError("BuildManifest.plist missing")
    manifest = plistlib.loads(rz.read_member(manifest_name))
    # Match by boardconfig (Info.DeviceClass). SupportedProductTypes is
    # empty in real BuildManifests; taking the first identity picks the
    # wrong kernelcache in multi-kernel IPSWs (e.g. iPad8,9 15.5 crash).
    # No match -> raise, entry skipped, runtime falls back to grab_kernelcache.
    boards = {str(b).lower() for b in boardconfigs if b}
    if not boards:
        raise RuntimeError(f"no boardconfig for {model}")
    path = None
    for ident in manifest.get("BuildIdentities", []):
        info = ident.get("Info", {})
        if str(info.get("Variant", "")).startswith("Research"):
            continue
        if str(info.get("DeviceClass", "")).lower() not in boards:
            continue
        cand = ((ident.get("Manifest", {}).get("KernelCache") or {})
                .get("Info", {}).get("Path"))
        if cand and cand in entries:
            path = cand
            break
    if not path:
        raise RuntimeError(f"no kernelcache for {model} boards={sorted(boards)}")
    e = entries[path]
    return {
        "url": url,
        "offset": rz.data_offset(e),
        "length": e["compressed"],
        "compression": e["method"],
        "uncompressedSize": e["uncompressed"],
        "crc32": e["crc"],
    }


def device_targets(device):
    for attempt in range(3):
        try:
            j = get_json(DEVICE_API.format(device=device))
            break
        except Exception:
            if attempt == 2:
                return []
            time.sleep(1 + attempt)
    boards = [b.get("boardconfig") for b in j.get("boards", []) if isinstance(b, dict)]
    if j.get("boardconfig"):
        boards.append(j["boardconfig"])
    out, seen = [], set()
    for fw in j.get("firmwares", []):
        version, build, url = (str(fw.get("version", "")),
                               str(fw.get("buildid", "")),
                               str(fw.get("url", "")))
        if not build or build in seen or not url.startswith("https://"):
            continue
        if not in_range(version):
            continue
        seen.add(build)
        out.append((device, build, version, url, tuple(sorted({b for b in boards if b}))))
    return out


def main():
    out_path = sys.argv[1] if len(sys.argv) > 1 else "KernelIndex.plist"
    devices = sorted({d["identifier"] for d in get_json(DEVICES_API, 60)
                      if str(d.get("identifier", "")).startswith(
                          ("iPhone", "iPad", "iPod"))})
    log(f"catalog: {len(devices)} devices")
    targets = []
    with ThreadPoolExecutor(max_workers=16) as pool:
        for rows in pool.map(device_targets, devices):
            targets.extend(rows)
    log(f"supported firmware pairs: {len(targets)}")
    if not targets:
        log("ERROR: no firmware pairs; ipsw.me unreachable?")
        return 1

    # Many models share one IPSW URL; resolve each unique URL once per model
    # only when needed, but cache the RemoteZip work by (url, model).
    entries, skipped = {}, []
    cache = {}

    def work(item):
        device, build, version, url, boards = item
        key = f"{device}|{build}"
        try:
            ck = (url, device)
            if ck not in cache:
                cache[ck] = kernel_entry(url, device, boards)
            entry = dict(cache[ck])
            entry["version"] = version
            return key, entry, None
        except Exception as exc:
            return key, None, f"{type(exc).__name__}: {exc}"

    done = 0
    with ThreadPoolExecutor(max_workers=24) as pool:
        futures = [pool.submit(work, t) for t in targets]
        for fut in as_completed(futures):
            key, entry, err = fut.result()
            done += 1
            if entry:
                entries[key] = entry
            else:
                skipped.append((key, err))
            if done % 200 == 0 or done == len(targets):
                log(f"progress {done}/{len(targets)} ok={len(entries)} "
                    f"skipped={len(skipped)}")

    if len(entries) < MIN_ENTRIES:
        log(f"ERROR: only {len(entries)} entries (< {MIN_ENTRIES}); "
            "refusing to ship a near-empty index")
        for key, err in skipped[:15]:
            log(f"  skipped {key}: {err}")
        return 1

    doc = {
        "schema": 2,
        "generatedAt": datetime.now(timezone.utc).isoformat(),
        "source": "ipsw.me catalog + Apple CDN ZIP central directories",
        "coverage": {"devices": len(devices), "pairs": len(targets),
                     "entries": len(entries), "skipped": len(skipped)},
        "entries": entries,
    }
    with open(out_path, "wb") as f:
        plistlib.dump(doc, f, fmt=plistlib.FMT_BINARY, sort_keys=True)
    log(f"wrote {out_path}: {os.path.getsize(out_path)} bytes, "
        f"{len(entries)} entries, {len(skipped)} skipped")
    for key, err in skipped[:15]:
        log(f"  skipped {key}: {err}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
