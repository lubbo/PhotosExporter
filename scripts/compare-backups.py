#!/usr/bin/env python3
"""Compare a backup written by the legacy exporter with one written by the new core.

    scripts/compare-backups.py OLD NEW [--old-previous P] [--new-previous P]

OLD / NEW are backup roots (a dated folder, or a Snapshot folder). With --*-previous, also checks that the
same files are hard-linked to the previous backup (an incremental run on top of an earlier one).

Compared per relative path: presence, size, modification date, Finder tags, hard-link group inside the
backup, and (optionally) whether the file is a hard link into the previous backup.
Intended differences that are skipped: `.converted/` folders (new) and converted JPEGs in albums (legacy
wrote one file per album, the new core links one file). Exit status 0 = equivalent, 1 = differences.
"""
import argparse
import ctypes
import os
import sys

TAGS_XATTR = b"com.apple.metadata:_kMDItemUserTags"
_libc = ctypes.CDLL(None, use_errno=True)
_libc.getxattr.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int]
_libc.getxattr.restype = ctypes.c_ssize_t
XATTR_NOFOLLOW = 1


def tags(path):
    p = os.fsencode(path)
    size = _libc.getxattr(p, TAGS_XATTR, None, 0, 0, XATTR_NOFOLLOW)
    if size <= 0:
        return b""
    buf = ctypes.create_string_buffer(size)
    _libc.getxattr(p, TAGS_XATTR, buf, size, 0, XATTR_NOFOLLOW)
    return buf.raw


def scan(root):
    """relative path -> (size, mtime, inode, is_converted_jpeg)"""
    files = {}
    converted_inodes = set()
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = os.path.relpath(dirpath, root)
        in_converted = ".converted" in rel_dir.split(os.sep)
        for name in filenames:
            if name == ".DS_Store":
                continue
            st = os.lstat(os.path.join(dirpath, name))
            if in_converted:
                converted_inodes.add(st.st_ino)
                continue
            rel = os.path.normpath(os.path.join(rel_dir, name))
            files[rel] = (st.st_size, int(st.st_mtime), st.st_ino)
    return files, converted_inodes


def inodes(root):
    result = set()
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            result.add(os.lstat(os.path.join(dirpath, name)).st_ino)
    return result


def groups(files, skip):
    by_inode = {}
    for rel, (_, _, ino) in files.items():
        if rel not in skip:
            by_inode.setdefault(ino, []).append(rel)
    return {rel: frozenset(by_inode[ino]) for rel, (_, _, ino) in files.items() if rel not in skip}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("old")
    parser.add_argument("new")
    parser.add_argument("--old-previous")
    parser.add_argument("--new-previous")
    parser.add_argument("--examples", type=int, default=15)
    args = parser.parse_args()

    print(f"scanning {args.old}", file=sys.stderr)
    old, _ = scan(args.old)
    print(f"scanning {args.new}", file=sys.stderr)
    new, new_converted = scan(args.new)

    # album JPEGs converted from HEIC: legacy wrote separate files, new links to .converted
    converted = {rel for rel, (_, _, ino) in new.items() if ino in new_converted}
    old_only = sorted(set(old) - set(new))
    new_only = sorted(set(new) - set(old))
    common = sorted(set(old) & set(new))

    problems = {
        "only in OLD": old_only,
        "only in NEW": new_only,
        "size differs": [p for p in common if p not in converted and old[p][0] != new[p][0]],
        "modification date differs": [p for p in common if p not in converted and old[p][1] != new[p][1]],
        "tags differ": [p for p in common if p not in converted
                        and tags(os.path.join(args.old, p)) != tags(os.path.join(args.new, p))],
    }
    old_groups, new_groups = groups(old, converted), groups(new, converted)
    problems["hard-link group differs"] = [p for p in common if p not in converted and old_groups[p] != new_groups[p]]

    if args.old_previous and args.new_previous:
        print("scanning previous backups", file=sys.stderr)
        old_prev, new_prev = inodes(args.old_previous), inodes(args.new_previous)
        problems["link to previous backup differs"] = [
            p for p in common if p not in converted and (old[p][2] in old_prev) != (new[p][2] in new_prev)]

    print(f"OLD: {len(old)} files   NEW: {len(new)} files ({len(converted)} converted album JPEGs skipped)")
    failed = False
    for label, paths in problems.items():
        status = "ok" if not paths else f"{len(paths)} DIFFERENCES"
        print(f"  {label:34} {status}")
        for p in paths[:args.examples]:
            detail = ""
            if p in old and p in new:
                detail = f"   old={old[p][:2]} new={new[p][:2]}"
            print(f"      {p}{detail}")
        failed |= bool(paths)
    print("EQUIVALENT" if not failed else "DIFFERENT")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
