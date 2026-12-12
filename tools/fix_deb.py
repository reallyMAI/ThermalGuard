#!/usr/bin/env python3
"""
fix_deb.py —— 把 theos 打出的 deb 修成设备 dpkg 能吃的样子。

要修两件事：
  1) FINALPACKAGE 会把 plist 转成二进制格式，PreferenceLoader 只认 XML
  2) Python tarfile 默认写 PAX header，设备 dpkg 报
     "unsupported PAX tar header type 'x'" —— 必须用 GNU_FORMAT
     （它也不认 ustar 的某些长路径处理，GNU 最稳）

用法：python3 tools/fix_deb.py <in.deb> [out.deb]
"""
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import plistlib

GNU = tarfile.GNU_FORMAT


def main():
    src = os.path.abspath(sys.argv[1])
    dst = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else src
    work = tempfile.mkdtemp(prefix="debfix.")

    subprocess.run(["ar", "x", src], cwd=work, check=True)
    for name in ("control.tar.gz", "data.tar.gz"):
        if not os.path.exists(os.path.join(work, name)):
            sys.exit("缺少 " + name)

    # control.tar.gz 原样保留（里面是 control + postinst，没有 plist）
    data_path = os.path.join(work, "data.tar.gz")
    extract = os.path.join(work, "data")
    os.makedirs(extract, exist_ok=True)

    with tarfile.open(data_path) as t:
        members = t.getmembers()
        t.extractall(extract)

    fixed = 0
    for m in members:
        if not m.name.endswith(".plist"):
            continue
        p = os.path.join(extract, m.name)
        if not os.path.exists(p):
            continue
        with open(p, "rb") as f:
            d = plistlib.load(f)
        with open(p, "wb") as f:
            plistlib.dump(d, f, fmt=plistlib.FMT_XML)
        fixed += 1

    with tarfile.open(data_path, "w:gz", format=GNU) as t:
        for m in members:
            p = os.path.join(extract, m.name)
            if not os.path.exists(p):
                continue
            t.add(p, arcname=m.name, recursive=False)

    if os.path.exists(dst):
        os.remove(dst)
    subprocess.run(["ar", "rc", dst, "debian-binary",
                    "control.tar.gz", "data.tar.gz"], cwd=work, check=True)
    shutil.rmtree(work, ignore_errors=True)
    print("fixed %d plists -> %s (%d bytes)" % (fixed, dst, os.path.getsize(dst)))


if __name__ == "__main__":
    main()
