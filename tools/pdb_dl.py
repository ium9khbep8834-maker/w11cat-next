"""Parallel range downloader for symbol server files.

Usage: python pdb_dl.py <url> <dest> [threads]
"""
import os
import sys
import threading
import time
import urllib.request

UA = {"User-Agent": "Microsoft-Symbol-Server/10.0"}


def main():
    url = sys.argv[1]
    dest = sys.argv[2]
    threads = int(sys.argv[3]) if len(sys.argv) > 3 else 8
    os.makedirs(os.path.dirname(dest), exist_ok=True)

    req = urllib.request.Request(url, headers=UA, method="HEAD")
    with urllib.request.urlopen(req, timeout=60) as r:
        final_url = r.geturl()
        total = int(r.headers.get("Content-Length", "0"))
    print("size:", total, "final host:", final_url.split("/")[2], flush=True)
    if total == 0:
        print("no content-length; abort")
        return

    if os.path.exists(dest) and os.path.getsize(dest) == total:
        print("already complete")
        return

    part = (total + threads - 1) // threads
    lock = threading.Lock()
    done = [0]
    t0 = time.time()
    errs = []

    with open(dest, "wb") as f:
        f.truncate(total)

    def worker(i):
        start = i * part
        end = min(total, start + part) - 1
        if start > end:
            return
        for attempt in range(8):
            try:
                rq = urllib.request.Request(final_url, headers={**UA, "Range": f"bytes={start}-{end}"})
                with urllib.request.urlopen(rq, timeout=120) as r:
                    if r.status not in (200, 206):
                        raise RuntimeError(f"status {r.status}")
                    pos = start
                    with open(dest, "r+b") as f:
                        f.seek(pos)
                        while True:
                            chunk = r.read(256 * 1024)
                            if not chunk:
                                break
                            f.seek(pos)
                            f.write(chunk)
                            pos += len(chunk)
                            with lock:
                                done[0] += len(chunk)
                                if int(time.time() - t0) % 5 == 0:
                                    pass
                    if pos == end + 1:
                        return
            except Exception as e:  # noqa
                with lock:
                    errs.append(f"part {i} attempt {attempt}: {e}")
                time.sleep(1)
        with lock:
            errs.append(f"part {i} FAILED")

    ts = [threading.Thread(target=worker, args=(i,), daemon=True) for i in range(threads)]
    for t in ts:
        t.start()
    while any(t.is_alive() for t in ts):
        time.sleep(5)
        el = time.time() - t0
        with lock:
            d = done[0]
        print(f"  {d/1048576:.1f}/{total/1048576:.1f} MB  {d/el/1024:.0f} KB/s", flush=True)
    for t in ts:
        t.join()
    sz = os.path.getsize(dest)
    el = time.time() - t0
    print(f"done size={sz} expected={total} elapsed={el:.0f}s avg={sz/el/1024:.0f}KB/s", flush=True)
    if errs:
        print("errors:", errs[:10])


if __name__ == "__main__":
    main()
