#!/usr/bin/env python3
# inject.py — chèn pubg47.dylib vào IPA (chạy PC/Mac đều được)
# cài: pip3 install lief
# dùng: python3 inject.py <in_decrypted.ipa> <pubg47.dylib> <out.ipa>
import os, sys, shutil, zipfile, plistlib, tempfile
import lief

def main():
    if len(sys.argv) < 4:
        print("usage: python inject.py <in.ipa> <dylib> <out.ipa>")
        return 1
    src, dylib, dst = sys.argv[1], sys.argv[2], sys.argv[3]
    work = tempfile.mkdtemp(prefix="pubg47_")
    try:
        with zipfile.ZipFile(src) as z:
            z.extractall(work)
        payload = os.path.join(work, "Payload")
        apps = [d for d in os.listdir(payload) if d.endswith(".app")]
        if not apps:
            print("! không thấy Payload/*.app")
            return 1
        app = os.path.join(payload, apps[0])
        with open(os.path.join(app, "Info.plist"), "rb") as f:
            info = plistlib.load(f)
        exe_name = info["CFBundleExecutable"]
        exe = os.path.join(app, exe_name)
        fw = os.path.join(app, "Frameworks")
        os.makedirs(fw, exist_ok=True)
        lib = os.path.basename(dylib)
        shutil.copy2(dylib, os.path.join(fw, lib))
        os.chmod(os.path.join(fw, lib), 0o755)
        install = "@executable_path/Frameworks/" + lib

        fat = lief.MachO.parse(exe)
        if fat is None:
            print("! không parse được Mach-O:", exe)
            return 1
        for b in fat:
            have = any(lc.name == install for lc in b.libraries)
            if not have:
                b.add_library(install)
            print("+ %s | cpu=%s | chèn %s" % (exe_name, b.header.cpu_type, install))
        fat.write(exe)

        out = zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, compresslevel=6)
        for root, dirs, files in os.walk(work):
            for fn in files:
                full = os.path.join(root, fn)
                rel = os.path.relpath(full, work)
                out.write(full, rel.replace(os.sep, "/"))
        out.close()
        print("OK ->", dst)
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)

if __name__ == "__main__":
    sys.exit(main())
