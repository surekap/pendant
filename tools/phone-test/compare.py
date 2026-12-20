#!/usr/bin/env python3
"""Compares the pages that receiver.py stored with the real page store of the Mac app.

    python3 compare.py --received <receiver folder> --vault <vault folder>

It only reads. It never follows a symbolic link, and it prints only four counts: no page names.
The vault layout is <vault>/raw-pages/<pendant ID>/<session>/<run>/<sequence>-<page>.raw, and
raw-pages must hold exactly one ID folder. The receiver layout is <folder>/pages/<session>/<run>/<sequence>-<page>.raw.
"""
import argparse
import hashlib
import os
import re
import stat
import sys

PAGE_NAME = re.compile(r"[0-9]+-[0-9]+\.raw")
NUMBER = re.compile(r"[0-9]+")


class CompareError(Exception):
    pass


def real_folder(path: str, what: str) -> None:
    try:
        mode = os.lstat(path).st_mode
    except OSError:
        raise CompareError(f"the {what} folder is missing") from None
    if not stat.S_ISDIR(mode):  # a symbolic link is not a real folder
        raise CompareError(f"the {what} folder is not a real folder")


def entries(path: str):
    """(name, lstat mode) for each entry; symbolic links stay symbolic links."""
    with os.scandir(path) as it:
        return [(e.name, e.stat(follow_symlinks=False).st_mode) for e in it]


def collect(base: str) -> dict:
    """Maps 'session/run/sequence-page.raw' to the path of each regular page file below base."""
    found = {}
    for session, mode in entries(base):
        if not (stat.S_ISDIR(mode) and NUMBER.fullmatch(session)):
            continue
        for run, mode in entries(os.path.join(base, session)):
            if not (stat.S_ISDIR(mode) and NUMBER.fullmatch(run)):
                continue
            folder = os.path.join(base, session, run)
            for name, mode in entries(folder):
                if stat.S_ISREG(mode) and PAGE_NAME.fullmatch(name):
                    found[f"{session}/{run}/{name}"] = os.path.join(folder, name)
    return found


def sha256_of(path: str) -> str:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    digest = hashlib.sha256()
    with os.fdopen(fd, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def compare(received: str, vault: str):
    real_folder(received, "received")
    real_folder(vault, "vault")
    pages = os.path.join(received, "pages")
    real_folder(pages, "received pages")
    raw_pages = os.path.join(vault, "raw-pages")
    real_folder(raw_pages, "vault raw-pages")
    ids = [name for name, mode in entries(raw_pages) if stat.S_ISDIR(mode)]
    if len(ids) != 1:
        raise CompareError(f"raw-pages must hold exactly one pendant ID folder, but holds {len(ids)}")
    phone = collect(pages)
    mac = collect(os.path.join(raw_pages, ids[0]))
    same = different = 0
    for key, path in phone.items():
        if key in mac:
            if sha256_of(path) == sha256_of(mac[key]):
                same += 1
            else:
                different += 1
    only_phone = sum(1 for key in phone if key not in mac)
    only_mac = sum(1 for key in mac if key not in phone)
    return same, different, only_phone, only_mac


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Compare received pages with the Mac page store (read-only).")
    parser.add_argument("--received", required=True)
    parser.add_argument("--vault", required=True)
    args = parser.parse_args(argv)
    try:
        same, different, only_phone, only_mac = compare(args.received, args.vault)
    except (CompareError, OSError) as error:
        print(f"error: {error.__class__.__name__ if isinstance(error, OSError) else error}", file=sys.stderr)
        return 1
    print(f"same: {same}")
    print(f"different: {different}")
    print(f"only on phone: {only_phone}")
    print(f"only on Mac: {only_mac}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
