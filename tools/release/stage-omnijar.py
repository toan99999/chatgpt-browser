#!/usr/bin/env python3
# stage-omnijar.py — B.6: Đóng gói runtime Gecko thành omni.ja bằng mozpack.
#
# Đọc các thư mục runtime từ Prebuilt Engine (dist/bin) và gom thành omni.ja
# bằng OmniJarFormatter của đúng Gecko revision (Firefox 161.0.1).
# Giữ NGUYÊN bên ngoài omni.ja (vòng đầu): các ngôn ngữ .lproj, PDF.js,
# Translations, dependentlibs.list, *.ini và default-theme/ (default-theme
# do AddGecko.sh chép riêng, như hiện tại).
#
# PHỤ THUỘC BẮT BUỘC (GPT sign-off B.6): sau B.2, job app-only KHÔNG checkout
# Gecko source, nên bộ công cụ mozpack + manifest đóng gói phải lấy từ đúng
# Gecko revision qua Prebuilt (tham số --mozpack-dir, trỏ tới bản mozpack
# đi kèm prebuilt) hoặc qua checkout Gecko có kiểm soát (--gecko-dir).
# KHÔNG lấy mozpack mới nhất từ upstream. Nếu không tìm thấy mozpack của
# đúng revision, script exit 2 và DỪNG — không đóng gói bằng zip thủ công
# (zip thường không viết lại chrome.manifest sang jar: URL, sẽ làm hỏng
# chrome:// và resource:// lúc chạy).
#
# Cách dùng:
#   # Kiểm tra trước (không ghi gì ra đĩa ngoài omni-plan.json):
#   python3 tools/release/stage-omnijar.py --prebuilt-dir engine-prebuilt \
#       --mozpack-dir engine-prebuilt/tools/mozpack --dry-run
#   # Đóng gói thật (ghi omni.ja + omni-includes.txt vào dist của prebuilt):
#   python3 tools/release/stage-omnijar.py --prebuilt-dir engine-prebuilt \
#       --mozpack-dir engine-prebuilt/tools/mozpack --pack
#
# API mozpack đã đối chiếu với Mozilla source docs + test_packager_formats.py:
#   from mozpack.packager.formats import OmniJarFormatter
#   from mozpack.copier import FileCopier
#   from mozpack.files import File
#   from mozpack.chrome.manifest import ManifestContent, ManifestResource
#   formatter = OmniJarFormatter(copier, "omni.ja", non_resources=[...])
#   formatter.add_base("app"); formatter.add(path, File(abspath))
#   formatter.add_manifest(ManifestContent(base, name, path))
#   copier.copy(out_dir)
# CHƯA XÁC MINH đối với mozpack của Gecko 161.0.1 (engine/firefox trong
# staging rỗng, không có mozpack để đối chiếu): constructor/methods có thể
# khác bản docs. Script kiểm tra từng symbol lúc chạy; sai là exit 2 kèm
# chẩn đoán, không đoán mò. Lần chạy đầu TIÊN phải là --dry-run.
#
# Nếu engine không nạp được omni.ja (lỗi runtime): DỪNG thử nghiệm
# packaging-only, chuyển phần sửa GRE/XRE sang C.4 (GPT sign-off B.6).
"""Stage Gecko runtime files from a Prebuilt Engine into omni.ja."""

import argparse
import json
import os
import sys
import zipfile

# Thư mục runtime gom vào omni.ja (vòng đầu). moz-src/ và actors/ chỉ gom khi
# thực sự tồn tại trong dist/bin — CHƯA XÁC MINH layout thật của dist/bin
# (staging không có objdir), nên script liệt kê rõ thư mục nào có/không.
DEFAULT_INCLUDE_DIRS = ["chrome", "modules", "moz-src", "actors"]
# Mẫu đường dẫn GIỮ LẠI bên ngoài omni.ja (không add vào jar, rsync vẫn chép rời).
KEEP_LOOSE_SUBSTRINGS = [".lproj", "pdfjs", "pdf.js", "translations"]
KEEP_LOOSE_NAMES = {"dependentlibs.list"}
KEEP_LOOSE_SUFFIXES = (".ini",)


def fail(msg, code=2):
    print(f"stage-omnijar: LỖI: {msg}", file=sys.stderr)
    raise SystemExit(code)


def find_mozpack(mozpack_dir, gecko_dir):
    """Tìm package mozpack của đúng Gecko revision. Trả về thư mục cha cần
    thêm vào sys.path (thư mục chứa thư mục `mozpack/`)."""
    candidates = []
    for base in [d for d in (mozpack_dir, gecko_dir) if d]:
        for sub in ("", "python", "python/mozbuild", "tools"):
            p = os.path.join(base, sub, "mozpack")
            candidates.append(p)
    for p in candidates:
        if os.path.isfile(os.path.join(p, "packager", "formats.py")) or os.path.isfile(
            os.path.join(p, "packager.py")
        ):
            parent = os.path.dirname(os.path.normpath(p))
            print(f"stage-omnijar: tìm thấy mozpack tại {p}")
            return parent
    fail(
        "không tìm thấy mozpack của đúng Gecko revision.\n"
        "  Đã thử: " + ", ".join(candidates) + "\n"
        "  Cung cấp --mozpack-dir trỏ tới bản mozpack đi kèm Prebuilt Engine "
        "(đúng Firefox 161.0.1), hoặc --gecko-dir là checkout Gecko đã kiểm soát. "
        "KHÔNG dùng mozpack mới nhất từ upstream."
    )


def import_mozpack(mozpack_parent):
    """Import API mozpack đã xác minh; thiếu symbol nào thì dừng kèm chẩn đoán."""
    sys.path.insert(0, mozpack_parent)
    try:
        from mozpack.packager.formats import OmniJarFormatter  # noqa: F401
        from mozpack.copier import FileCopier  # noqa: F401
        from mozpack.files import File  # noqa: F401
        from mozpack.chrome.manifest import (  # noqa: F401
            ManifestContent,
            ManifestResource,
        )
    except ImportError as e:
        fail(
            f"không import được API mozpack đã xác minh ({e}). "
            "Đối chiếu lại với mozpack của Gecko 161.0.1 "
            "(python/mozbuild/mozpack trong mozilla-central) trước khi chạy tiếp."
        )
    import inspect

    sig = inspect.signature(OmniJarFormatter.__init__)
    print(f"stage-omnijar: OmniJarFormatter.__init__{sig}")
    return OmniJarFormatter, FileCopier, File, ManifestContent, ManifestResource


def keep_loose(relpath):
    """True nếu đường dẫn tương đối phải ở NGOÀI omni.ja (vòng đầu)."""
    name = os.path.basename(relpath)
    if name in KEEP_LOOSE_NAMES or name.endswith(KEEP_LOOSE_SUFFIXES):
        return True
    lowered = relpath.lower()
    return any(s in lowered for s in KEEP_LOOSE_SUBSTRINGS)


def parse_chrome_manifest(manifest_path):
    """Đọc chrome.manifest (định dạng: <loại> <tên> <đường dẫn> [...]).

    Trả về (entries, unhandled): entries là các tuple (kind, name, path)
    cho content/locale/skin/resource; unhandled là các dòng khác.
    """
    entries, unhandled = [], []
    with open(manifest_path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            kind = parts[0]
            if kind in ("content", "locale", "skin", "resource") and len(parts) >= 3:
                entries.append((kind, parts[1], parts[2]))
            elif kind == "manifest" and len(parts) >= 2:
                # Sub-manifest: ghi nhận để operator đối chiếu, không tự xử lý.
                unhandled.append(line)
            else:
                unhandled.append(line)
    return entries, unhandled


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--prebuilt-dir", help="Thư mục prebuilt (chứa dist/)")
    ap.add_argument("--dist-dir", help="Trỏ thẳng tới dist/ (thay cho --prebuilt-dir)")
    ap.add_argument("--mozpack-dir", help="Thư mục chứa mozpack của đúng revision")
    ap.add_argument("--gecko-dir", help="Checkout Gecko đã kiểm soát (để tìm mozpack)")
    ap.add_argument("--include-dirs", default=",".join(DEFAULT_INCLUDE_DIRS),
                    help="Thư mục runtime gom vào omni.ja, cách nhau bằng dấu phẩy")
    ap.add_argument("--out", help="Thư mục đích (mặc định: <dist>/)")
    ap.add_argument("--dry-run", action="store_true",
                    help="Chỉ kiểm tra + ghi omni-plan.json, không ghi omni.ja")
    ap.add_argument("--pack", action="store_true",
                    help="Đóng gói thật omni.ja + omni-includes.txt")
    args = ap.parse_args()

    if bool(args.dry_run) == bool(args.pack):
        fail("chọn đúng một trong --dry-run hoặc --pack")
    if not args.mozpack_dir and not args.gecko_dir:
        fail("thiếu nguồn mozpack: cần --mozpack-dir hoặc --gecko-dir (đúng revision, không lấy upstream mới nhất)")

    dist_dir = args.dist_dir
    if not dist_dir:
        if not args.prebuilt_dir:
            fail("cần --prebuilt-dir hoặc --dist-dir")
        dist_dir = os.path.join(args.prebuilt_dir, "dist")
    bin_dir = os.path.join(dist_dir, "bin")
    if not os.path.isdir(bin_dir):
        fail(f"không tìm thấy dist/bin tại {bin_dir} (prebuilt chưa giải nén?)")
    out_dir = args.out or dist_dir

    mozpack_parent = find_mozpack(args.mozpack_dir, args.gecko_dir)
    OmniJarFormatter, FileCopier, File, ManifestContent, ManifestResource = import_mozpack(mozpack_parent)

    # --- Liệt kê file runtime ---
    include_dirs = [d.strip() for d in args.include_dirs.split(",") if d.strip()]
    present, missing = [], []
    to_add, kept_loose = [], []
    for d in include_dirs:
        top = os.path.join(bin_dir, d)
        if not os.path.isdir(top):
            missing.append(d)
            continue
        present.append(d)
        for root, _dirs, files in os.walk(top):
            for name in files:
                full = os.path.join(root, name)
                rel = os.path.relpath(full, bin_dir).replace(os.sep, "/")
                (kept_loose if keep_loose(rel) else to_add).append(rel)
    print(f"stage-omnijar: thư mục gom được: {present}; không có trong dist/bin: {missing}")
    print(f"stage-omnijar: {len(to_add)} file vào omni.ja, {len(kept_loose)} file giữ rời")
    if not to_add:
        fail("không có file nào để gom vào omni.ja — kiểm tra lại --include-dirs và dist/bin")

    # --- chrome.manifest: manifest entries phải đăng ký TRƯỚC khi add file
    # (JarFormatter yêu cầu), để formatter viết lại thành jar: URL. ---
    manifest_path = os.path.join(bin_dir, "chrome.manifest")
    manifest_entries, unhandled = [], []
    if os.path.isfile(manifest_path):
        manifest_entries, unhandled = parse_chrome_manifest(manifest_path)
        print(f"stage-omnijar: chrome.manifest có {len(manifest_entries)} entry xử lý được, "
              f"{len(unhandled)} dòng chưa xử lý")
        if unhandled:
            print("stage-omnijar: dòng chrome.manifest chưa xử lý (cần đối chiếu thủ công):", file=sys.stderr)
            for line in unhandled:
                print(f"  {line}", file=sys.stderr)
    else:
        print("stage-omnijar: CẢNH BÁO: không có dist/bin/chrome.manifest — "
              "omni.ja sẽ không có manifest entries; kiểm tra lại layout dist/bin.", file=sys.stderr)

    # --- Chạy formatter (cả --dry-run cũng chạy để xác minh API + nội dung) ---
    copier = FileCopier()
    formatter = OmniJarFormatter(copier, "omni.ja", non_resources=[])
    formatter.add_base("app")
    for kind, name, path in manifest_entries:
        base = ""  # chrome.manifest nằm ở gốc dist/bin
        if kind == "resource":
            formatter.add_manifest(ManifestResource(base, name, path))
        else:
            formatter.add_manifest(ManifestContent(base, name, path))
    for rel in sorted(to_add):
        formatter.add(rel, File(os.path.join(bin_dir, rel)))

    registry_paths = sorted(copier.paths()) if hasattr(copier, "paths") else []
    print(f"stage-omnijar: registry sau khi format: {registry_paths}")
    chrome_manifest = None
    if "chrome.manifest" in registry_paths:
        try:
            chrome_manifest = copier["chrome.manifest"].open().read()
            if isinstance(chrome_manifest, bytes):
                chrome_manifest = chrome_manifest.decode("utf-8", "replace")
        except Exception as e:  # noqa: BLE001 — chỉ để in chẩn đoán
            print(f"stage-omnijar: không đọc được chrome.manifest đã sinh ({e})", file=sys.stderr)

    plan = {
        "dist_dir": os.path.abspath(dist_dir),
        "include_dirs_present": present,
        "include_dirs_missing": missing,
        "files_in_omnijar": len(to_add),
        "files_kept_loose": sorted(kept_loose),
        "manifest_entries": len(manifest_entries),
        "manifest_unhandled_lines": unhandled,
        "registry_paths": registry_paths,
        "generated_chrome_manifest": chrome_manifest,
        "note": "default-theme/ o NGOAI omni.ja (AddGecko.sh chep rieng). "
                "Neu engine khong nap duoc omni.ja: DUNG, chuyen sua GRE/XRE sang C.4.",
    }
    plan_path = os.path.join(out_dir, "omni-plan.json")
    os.makedirs(out_dir, exist_ok=True)
    with open(plan_path, "w", encoding="utf-8") as f:
        json.dump(plan, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print(f"stage-omnijar: đã ghi {plan_path}")

    if args.dry_run:
        print("stage-omnijar: --dry-run xong — kiểm tra omni-plan.json "
              "(đặc biệt generated_chrome_manifest phải trỏ jar:omni.ja!) "
              "trước khi chạy --pack.")
        return 0

    # --- --pack: ghi omni.ja + omni-includes.txt (AddGecko.sh dùng để exclude) ---
    # copier.copy() ghi cả omni.ja VÀ chrome.manifest đã viết lại (jar: URL)
    # vào out_dir (mặc định là dist/); AddGecko.sh ưu tiên bản chrome.manifest
    # này thay cho bản gốc trong dist/bin/.
    copier.copy(out_dir)
    omni_path = os.path.join(out_dir, "omni.ja")
    if not os.path.isfile(omni_path):
        fail(f"copier.copy xong nhưng không thấy {omni_path}")
    with zipfile.ZipFile(omni_path) as zf:
        bad = zf.testzip()
        names = zf.namelist()
    if bad is not None:
        fail(f"omni.ja lỗi CRC tại entry {bad}")
    print(f"stage-omnijar: omni.ja OK ({len(names)} entries, {os.path.getsize(omni_path)} byte)")
    includes_path = os.path.join(out_dir, "omni-includes.txt")
    with open(includes_path, "w", encoding="utf-8") as f:
        for d in present:
            f.write(d + "\n")
    print(f"stage-omnijar: đã ghi {includes_path} (AddGecko.sh dùng để exclude khỏi rsync rời)")
    print("stage-omnijar: KIỂM THỬ BẮT BUỘC: cài bản dùng omni.ja lên TrollStore, "
          "mở about:*, PDF.js, Dịch trang — lỗi đường dẫn resource:// thì dừng, sang C.4.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
