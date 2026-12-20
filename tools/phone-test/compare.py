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
# The Mac app writes a page to such a file beside it, and then gives it the name of the page.
TEMPORARY_PAGE = re.compile(r"[0-9]+-[0-9]+\.raw\.sb-.+")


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
    """(name, lstat mode) for each entry; symbolic links stay symbolic links. A temporary file of the Mac app
    may be gone before its mode is read: it is left out."""
    found = []
    with os.scandir(path) as it:
        for e in it:
            try:
                found.append((e.name, e.stat(follow_symlinks=False).st_mode))
            except FileNotFoundError:
                if not TEMPORARY_PAGE.fullmatch(e.name):
                    raise
    return found


def ignorable(name: str) -> bool:
    return name == ".DS_Store" or name.startswith(".tmp-")


def collect(base: str, side: str) -> dict:
    """Maps 'session/run/sequence-page.raw' to the path of each regular page file below base.
    An entry with an unexpected name or type is an error (the receiver and the Mac app make no others)."""
    found = {}

    def unexpected():
        return CompareError(f"an unexpected entry in the {side} folder (name or type)")

    for session, mode in entries(base):
        if ignorable(session):
            continue
        if not (stat.S_ISDIR(mode) and NUMBER.fullmatch(session)):
            raise unexpected()
        for run, mode in entries(os.path.join(base, session)):
            if ignorable(run):
                continue
            if not (stat.S_ISDIR(mode) and NUMBER.fullmatch(run)):
                raise unexpected()
            folder = os.path.join(base, session, run)
            for name, mode in entries(folder):
                if ignorable(name) or (stat.S_ISREG(mode) and TEMPORARY_PAGE.fullmatch(name)):
                    continue
                if not (stat.S_ISREG(mode) and PAGE_NAME.fullmatch(name)):
                    raise unexpected()
                found[f"{session}/{run}/{name}"] = os.path.join(folder, name)
    return found


def sha256_of(path: str, side: str) -> str:
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        digest = hashlib.sha256()
        with os.fdopen(fd, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                digest.update(chunk)
        return digest.hexdigest()
    except OSError:
        raise CompareError(f"a file in the {side} folder could not be read") from None


def compare(received: str, vault: str):
    real_folder(received, "received")
    real_folder(vault, "vault")
    pages = os.path.join(received, "pages")
    real_folder(pages, "received pages")
    raw_pages = os.path.join(vault, "raw-pages")
    real_folder(raw_pages, "vault raw-pages")
    ids = []
    for name, mode in entries(raw_pages):
        if ignorable(name):
            continue
        if not stat.S_ISDIR(mode):
            raise CompareError("an unexpected entry in the vault raw-pages folder (type)")
        ids.append(name)
    if len(ids) != 1:
        raise CompareError(f"raw-pages must hold exactly one pendant ID folder, but holds {len(ids)}")
    phone = collect(pages, "received")
    mac = collect(os.path.join(raw_pages, ids[0]), "vault")
    same = different = 0
    for key, path in phone.items():
        if key in mac:
            if sha256_of(path, "received") == sha256_of(mac[key], "vault"):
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
        print(f"error: {error.__class__.__name__ if isinstance(error, OSError) else error}", file=sys.stderr)  # no file names
        return 1
    print(f"same: {same}")
    print(f"different: {different}")
    print(f"only on phone: {only_phone}")
    print(f"only on Mac: {only_mac}")
    if same == 0:
        print("warning: no page is the same on both sides", file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
