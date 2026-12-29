"""在本机检查待发布文件中的个人路径。报告只显示文件名和命中类别。"""
import argparse
import os
from pathlib import Path
import sys
import zipfile


def scan(data, patterns):
    return {label for label, tokens in patterns if any(token in data for token in tokens)}


def check(path, patterns):
    found = scan(path.read_bytes(), patterns)
    # 安卓的 Flutter 路径通常藏在压缩后的 libapp.so，必须查看解压内容。
    if path.suffix.lower() in (".apk", ".zip"):
        with zipfile.ZipFile(path) as archive:
            for item in archive.infolist():
                if Path(item.filename).suffix.lower() in (".jks", ".keystore", ".p12", ".pfx", ".dpapi"):
                    found.add("signing file")
                found.update(scan(archive.read(item), patterns))
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", type=Path, nargs="+")
    args = parser.parse_args()
    # 同时覆盖 Windows 原生路径、文件网址和 Android 构建机上的 Unix 路径。
    home = str(Path.home())
    values = [("home path", home), ("home path", home.replace(chr(92), "/"))]
    for name in ("GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL", "PRIVATE_DESK_LOCAL_MARKER"):
        if os.environ.get(name):
            values.append(("local identifier", os.environ[name]))
    patterns = [(label, (value.encode(), value.encode("utf-16le"))) for label, value in values]
    failed = False
    for path in args.files:
        try:
            hits = check(path, patterns)
        except (OSError, RuntimeError, zipfile.BadZipFile):
            hits = {"unable to inspect"}
        print(path.name, ", ".join(sorted(hits)) if hits else "OK")
        failed |= bool(hits)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
