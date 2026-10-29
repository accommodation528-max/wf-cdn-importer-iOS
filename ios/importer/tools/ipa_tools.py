# -*- coding: utf-8 -*-
"""IPA 小工具：改 Info.plist（保留每个条目属性）、以及注入结果核对。

用法：
  python ipa_tools.py patch <in.ipa> <out.ipa> KEY=VALUE [KEY=VALUE ...]
      · VALUE 为 1/0/true/false 时写成布尔；以 "[" 开头按逗号分成数组；其余写字符串
  python ipa_tools.py check <ipa> [--dylib <CdnImporter.dylib>]
      · 打印条目数、关键 plist 键、内嵌 dylib 的字节数与 sha256、主二进制的 ncmds/sizeofcmds、
        LC_LOAD_DYLIB 里的 install name、以及整包 CRC 校验
"""
import argparse
import hashlib
import io
import os
import plistlib
import struct
import sys
import zipfile


def find_payload_plist(names):
    hits = [n for n in names
            if n.startswith("Payload/") and n.endswith(".app/Info.plist") and n.count("/") == 2]
    return hits


def parse_value(text):
    low = text.strip().lower()
    if low in ("1", "true", "yes"):
        return True
    if low in ("0", "false", "no"):
        return False
    if text.startswith("["):
        body = text.strip()[1:-1]
        return [p.strip() for p in body.split(",") if p.strip()]
    return text


def cmd_patch(args):
    pairs = args.pairs or []
    with zipfile.ZipFile(args.src, "r") as zin:
        names = zin.namelist()
        hits = find_payload_plist(names)
        if len(hits) != 1:
            print("找不到唯一的主 Info.plist：%r" % hits)
            return 2
        plist_name = hits[0]
        raw = zin.read(plist_name)
        info = plistlib.loads(raw)
        before = dict(info)
        for pair in pairs:
            if "=" not in pair:
                print("跳过无法解析的参数：%s" % pair)
                continue
            key, value = pair.split("=", 1)
            info[key.strip()] = parse_value(value)
        changed = {k: info[k] for k in info if before.get(k) != info.get(k)}
        print("主 plist：%s" % plist_name)
        print("改动键：%r" % changed)
        new_raw = plistlib.dumps(info, fmt=plistlib.FMT_BINARY, sort_keys=False)

        with zipfile.ZipFile(args.dst, "w") as zout:
            for zi in zin.infolist():
                data = new_raw if zi.filename == plist_name else zin.read(zi.filename)
                nzi = zipfile.ZipInfo(zi.filename, zi.date_time)
                nzi.compress_type = zi.compress_type
                nzi.external_attr = zi.external_attr
                nzi.internal_attr = zi.internal_attr
                nzi.create_system = zi.create_system
                nzi.comment = zi.comment
                nzi.extra = b""
                zout.writestr(nzi, data)
    print("已写出：%s（%.1f MB）" % (args.dst, os.path.getsize(args.dst) / 1e6))
    return 0


def sha256_of(zf, name):
    h = hashlib.sha256()
    with zf.open(name) as f:
        while True:
            b = f.read(4 * 1024 * 1024)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def cmd_check(args):
    with zipfile.ZipFile(args.ipa, "r") as zf:
        names = zf.namelist()
        print("条目数：%d" % len(names))
        bad = zf.testzip()
        print("CRC 校验：%s" % ("全部通过" if bad is None else ("失败于 %s" % bad)))

        hits = find_payload_plist(names)
        print("主 plist：%r" % hits)
        if len(hits) == 1:
            info = plistlib.loads(zf.read(hits[0]))
            for key in ("CFBundleIdentifier", "CFBundleExecutable", "CFBundleVersion",
                        "MinimumOSVersion", "UIFileSharingEnabled",
                        "LSSupportsOpeningDocumentsInPlace", "UISupportsDocumentBrowser"):
                if key in info:
                    print("  %-32s %r" % (key, info[key]))

        bang = hits[0].rsplit("/", 1)[0] + "/" if hits else "Payload/"
        exec_name = None
        if len(hits) == 1:
            exec_name = plistlib.loads(zf.read(hits[0])).get("CFBundleExecutable")
        main_name = bang + (exec_name or "")

        dylibs = [n for n in names if n.endswith("/CdnImporter.dylib")]
        print("内嵌 dylib：%r" % dylibs)
        for d in dylibs:
            zi = zf.getinfo(d)
            print("  %s  %d B（压缩后 %d）mode=%o  sha256=%s" % (
                d, zi.file_size, zi.compress_size,
                (zi.external_attr >> 16) & 0o7777, sha256_of(zf, d)))

        if args.dylib and os.path.exists(args.dylib):
            want = hashlib.sha256(open(args.dylib, "rb").read()).hexdigest()
            got = sha256_of(zf, dylibs[0]) if dylibs else None
            print("  与本地 dylib 比对：%s" % ("一致" if got == want else "不一致（want %s）" % want))

        if main_name in names:
            blob = zf.read(main_name)
            print("主二进制：%s  %d B  sha256=%s" % (
                main_name, len(blob), hashlib.sha256(blob).hexdigest()))
            magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack_from("<8I", blob, 0)
            print("  magic=0x%08x filetype=%d ncmds=%d sizeofcmds=%d 命令区结束 @%d" % (
                magic, filetype, ncmds, sizeofcmds, 32 + sizeofcmds))
            off = 32
            found = []
            for _ in range(ncmds):
                cmd, size = struct.unpack_from("<2I", blob, off)
                if cmd in (0xC, 0x8000001C):  # LC_LOAD_DYLIB / LC_LAZY_LOAD_DYLIB
                    name_off = struct.unpack_from("<I", blob, off + 8)[0]
                    raw = blob[off + name_off: off + size].split(b"\x00", 1)[0]
                    found.append((off, size, raw.decode("utf-8", "replace")))
                off += size
            print("  LC_LOAD_DYLIB 共 %d 条，含 CdnImporter 的：" % len(found))
            for o, s, n in found:
                if "CdnImporter" in n:
                    print("    @%d cmdsize=%d %s" % (o, s, n))
            if not any("CdnImporter" in n for _, _, n in found):
                print("    （没有！注入没生效）")
        else:
            print("主二进制没找到：预期 %s" % main_name)
    return 0


def main(argv):
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("patch")
    p.add_argument("src")
    p.add_argument("dst")
    p.add_argument("pairs", nargs="*")
    p.set_defaults(func=cmd_patch)
    c = sub.add_parser("check")
    c.add_argument("ipa")
    c.add_argument("--dylib", default="")
    c.set_defaults(func=cmd_check)
    args = ap.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
