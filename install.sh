# ============================================================
#  undo_vault.py — full undo: restore everything to original
#  1) decrypts all .enc files (phone + downloaded from Telegram)
#  2) distributes images/videos to their original folders
#  3) cleans _progress.txt, _sent_parts.txt, _tmp
#  4) optionally deletes .enc files
#  5) verifies every restored file
# ============================================================
import os, sys, io, zipfile, shutil, time
from pathlib import Path
from Crypto.Cipher import AES
from Crypto.Protocol.KDF import PBKDF2

# ============================================================
#  Same keys as the tool
# ============================================================
INNER_PASS = b"10010"
SALT       = b"fixed_salt_gru_189"

# ============================================================
#  Paths
# ============================================================
BASE        = Path("/storage/emulated/0")
FOLDER_NAME = "vault_encrypted_gru_189"
PART_PREFIX = "package"

# Sources for .enc files: phone first + Telegram download as fallback
ENC_SOURCES = [
    BASE / FOLDER_NAME,
    BASE / "Telegram",
    BASE / "Download" / "Telegram",
    BASE / "Download",
]

# Temporary restore dir (before distribution)
RESTORE_TMP = BASE / "RESTORED"

# Distribution targets
DEST_CAMERA      = BASE / "DCIM" / "Camera"
DEST_SCREENSHOTS = BASE / "DCIM" / "Screenshots"
DEST_MOVIES      = BASE / "Movies"
DEST_WHATSAPP    = BASE / "Android" / "media" / "com.whatsapp" / "WhatsApp" / "Media" / "WhatsApp Images"
DEST_PICTURES    = BASE / "Pictures"
DEST_TELEGRAM    = BASE / "Telegram"

# Cleanup files
PROGRESS_FILE = BASE / "_progress.txt"
SENT_LOG      = BASE / "_sent_parts.txt"
TEMP_DIR      = BASE / FOLDER_NAME / "_tmp"

# ============================================================
#  Helpers
# ============================================================
def make_key(pwd: bytes) -> bytes:
    return PBKDF2(pwd, SALT, dkLen=32, count=200000)

def aes_decrypt(pwd: bytes, data: bytes) -> bytes:
    key = make_key(pwd)
    iv = data[:16]
    ct = data[16:]
    cipher = AES.new(key, AES.MODE_CBC, iv)
    plain = cipher.decrypt(ct)
    pad = plain[-1]
    if pad < 1 or pad > 16:
        raise ValueError("bad padding")
    return plain[:-pad]

def format_size(n):
    if n < 1024: return f"{n} B"
    if n < 1024*1024: return f"{n/1024:.1f} KB"
    if n < 1024*1024*1024: return f"{n/1024/1024:.2f} MB"
    return f"{n/1024/1024/1024:.2f} GB"

def ask(prompt, default="n"):
    ans = input(f"{prompt} (y/n) [{default}]: ").strip().lower()
    return ans or default

def decrypt_one(enc_path: Path, out_dir: Path) -> int:
    raw = enc_path.read_bytes()
    zdata = aes_decrypt(INNER_PASS, raw)
    out_dir.mkdir(parents=True, exist_ok=True)
    count = 0
    with zipfile.ZipFile(io.BytesIO(zdata)) as z:
        for info in z.infolist():
            target = (out_dir / info.filename).resolve()
            # block path traversal
            if not str(target).startswith(str(out_dir.resolve())):
                continue
            with z.open(info) as src, open(target, "wb") as dst:
                dst.write(src.read())
            count += 1
    return count

# ============================================================
#  Restore steps
# ============================================================
def find_enc_files() -> list[Path]:
    found = []
    seen_names = set()
    for src in ENC_SOURCES:
        if not src.exists():
            continue
        for p in sorted(src.glob("*.enc")):
            if p.name in seen_names:
                continue
            seen_names.add(p.name)
            found.append(p)
    return found

def step_decrypt(enc_files: list[Path]):
    print("\n" + "="*60)
    print("  [1] DECRYPT")
    print("="*60)
    print(f"  Found {len(enc_files)} .enc file(s):\n")
    for f in enc_files:
        print(f"    - {f.name} ({format_size(f.stat().st_size)})")
    print()

    RESTORE_TMP.mkdir(parents=True, exist_ok=True)
    total = 0
    failed = 0
    for i, enc in enumerate(enc_files, 1):
        try:
            n = decrypt_one(enc, RESTORE_TMP)
            total += n
            print(f"  [{i}/{len(enc_files)}] {enc.name} -> {n} file(s)")
        except Exception as e:
            print(f"  [x] Failed {enc.name}: {e}")
            failed += 1
    print(f"\n  [OK] Extracted {total} file(s) into: {RESTORE_TMP}")
    if failed:
        print(f"  [!] Failed to decrypt {failed} file(s) - check key/file")
    return total, failed

def classify(file: Path) -> Path:
    name = file.name
    lower = name.lower()
    if lower.startswith("screenshot") or "screenshot" in lower:
        return DEST_SCREENSHOTS
    if lower.startswith(("img-", "wa0", "wa00")) or "whatsapp" in lower:
        return DEST_WHATSAPP
    if lower.startswith(("vid_", "vid-")) or lower.endswith((".mp4", ".mkv", ".mov", ".webm")):
        return DEST_MOVIES
    if lower.startswith(("img_", "img-", "202", "dsc_", "pxl_", "٢٠٢٦", "٢٠٢٥", "٢٠٢٤")):
        return DEST_CAMERA
    if lower.startswith(("telegram", "photo_", "video_")) and "telegram" in str(file).lower():
        return DEST_TELEGRAM
    return DEST_PICTURES

def safe_move(src: Path, dest_dir: Path) -> bool:
    dest_dir.mkdir(parents=True, exist_ok=True)
    target = dest_dir / src.name
    if target.exists():
        stem, suf = src.stem, src.suffix
        for i in range(1, 1000):
            alt = dest_dir / f"{stem}_{i}{suf}"
            if not alt.exists():
                target = alt
                break
    try:
        shutil.move(str(src), str(target))
        return True
    except Exception as e:
        print(f"  [!] Failed to move {src.name}: {e}")
        return False

def step_distribute():
    print("\n" + "="*60)
    print("  [2] DISTRIBUTE FILES TO ORIGINAL FOLDERS")
    print("="*60)
    if not RESTORE_TMP.exists():
        print("  [!] RESTORED folder does not exist")
        return {}
    items = [p for p in RESTORE_TMP.iterdir() if p.is_file()]
    if not items:
        print("  [OK] RESTORED is empty")
        return {}
    print(f"  {len(items)} file(s) to distribute...\n")

    counts = {"screenshots": 0, "camera": 0, "movies": 0, "whatsapp": 0,
              "pictures": 0, "telegram": 0, "fail": 0}

    for f in items:
        dest = classify(f)
        if safe_move(f, dest):
            dname = dest.name
            if dest == DEST_SCREENSHOTS: counts["screenshots"] += 1
            elif dest == DEST_CAMERA: counts["camera"] += 1
            elif dest == DEST_MOVIES: counts["movies"] += 1
            elif dest == DEST_WHATSAPP: counts["whatsapp"] += 1
            elif dest == DEST_PICTURES: counts["pictures"] += 1
            elif dest == DEST_TELEGRAM: counts["telegram"] += 1
            print(f"  -> {dname}/{f.name}")
        else:
            counts["fail"] += 1

    print()
    print("  Result:")
    for k, v in counts.items():
        if v:
            print(f"    {k:12s}: {v}")
    return counts

def step_verify():
    print("\n" + "="*60)
    print("  [3] VERIFY RESTORED FILES")
    print("="*60)
    try:
        from PIL import Image
        has_pil = True
    except ImportError:
        has_pil = False
        print("  [!] PIL not installed - skipping deep verify (pip install pillow)")

    dirs = [DEST_CAMERA, DEST_SCREENSHOTS, DEST_MOVIES, DEST_WHATSAPP, DEST_PICTURES]
    total = 0
    ok = 0
    broken = 0
    for d in dirs:
        if not d.exists():
            continue
        for f in d.rglob("*"):
            if not f.is_file():
                continue
            if f.suffix.lower() not in (".jpg", ".jpeg", ".png", ".webp", ".mp4", ".mkv", ".mov"):
                continue
            total += 1
            sz = f.stat().st_size
            if sz < 5000:
                print(f"  [TINY {sz}B] {f}")
                broken += 1
                continue
            if has_pil and f.suffix.lower() in (".jpg", ".jpeg", ".png", ".webp"):
                try:
                    Image.open(f).verify()
                    ok += 1
                except Exception as e:
                    print(f"  [BROKEN] {f}: {e}")
                    broken += 1
            else:
                ok += 1
    print(f"\n  total={total} ok={ok} tiny/broken={broken}")
    return total, ok, broken

def step_cleanup(enc_files: list[Path], delete_enc: bool):
    print("\n" + "="*60)
    print("  [4] CLEANUP")
    print("="*60)

    # RESTORED should be empty now
    if RESTORE_TMP.exists():
        remaining = list(RESTORE_TMP.iterdir())
        if not remaining:
            try:
                RESTORE_TMP.rmdir()
                print("  [OK] Removed empty RESTORED folder")
            except Exception as e:
                print(f"  [!] Could not remove RESTORED: {e}")
        else:
            print(f"  [!] RESTORED still has {len(remaining)} item(s)")

    # _tmp
    if TEMP_DIR.exists():
        items = list(TEMP_DIR.iterdir())
        if items:
            print(f"  [!] _tmp has {len(items)} item(s) - moved to _recovered_from_tmp")
            rec = BASE / "_recovered_from_tmp"
            rec.mkdir(exist_ok=True)
            for it in items:
                try:
                    shutil.move(str(it), str(rec / it.name))
                except: pass
        try:
            TEMP_DIR.rmdir()
            print("  [OK] Removed _tmp")
        except: pass

    # _progress.txt
    if PROGRESS_FILE.exists():
        if ask("  Delete _progress.txt (old data)?", "y") == "y":
            PROGRESS_FILE.unlink()
            print("  [OK] Removed _progress.txt")
        else:
            print("  [i] Kept _progress.txt")

    # _sent_parts.txt
    if SENT_LOG.exists():
        if ask("  Delete _sent_parts.txt?", "y") == "y":
            SENT_LOG.unlink()
            print("  [OK] Removed _sent_parts.txt")

    # .enc files
    if enc_files and delete_enc:
        print(f"\n  Deleting {len(enc_files)} .enc file(s)...")
        deleted = 0
        for f in enc_files:
            try:
                f.unlink()
                deleted += 1
            except Exception as e:
                print(f"  [!] Failed to delete {f.name}: {e}")
        print(f"  [OK] Deleted {deleted} .enc file(s)")
    elif enc_files:
        print(f"  [i] Kept {len(enc_files)} .enc file(s) as backup")
        for f in enc_files:
            print(f"      - {f}")

def main():
    print("="*60)
    print("  UNDO VAULT — RESTORE EVERYTHING")
    print("="*60)
    print(f"  BASE: {BASE}")
    print()

    enc_files = find_enc_files()
    print(f"[i] Found {len(enc_files)} .enc file(s)")
    if not enc_files:
        print("[!] No .enc files - nothing to decrypt.")
        print("    Are packages downloaded from Telegram? Put them in:")
        print(f"      {BASE / FOLDER_NAME}")
        return

    print("\nThis will:")
    print("  1. Decrypt every .enc file")
    print("  2. Distribute images/videos to their original folders")
    print("  3. Verify file integrity")
    print("  4. Clean _progress.txt, _tmp (and maybe delete .enc)")
    print()
    if ask("  Continue?", "y") != "y":
        print("  Cancelled.")
        return

    total_dec, failed_dec = step_decrypt(enc_files)
    if total_dec == 0:
        print("\n[!] Nothing extracted - stopping.")
        return

    step_distribute()
    step_verify()

    print()
    if ask("  Delete .enc files after restore?", "n") == "y":
        delete_enc = True
    else:
        delete_enc = False
    step_cleanup(enc_files, delete_enc)

    print("\n" + "="*60)
    print("  [OK] COMPLETE - everything restored")
    print("="*60)
    print(f"  Photos in:    {DEST_CAMERA}")
    print(f"  Screenshots:  {DEST_SCREENSHOTS}")
    print(f"  Videos in:    {DEST_MOVIES}")
    print(f"  WhatsApp:     {DEST_WHATSAPP}")
    print(f"  Pictures:     {DEST_PICTURES}")
    print("="*60)

if __name__ == "__main__":
    main()
