#!/bin/bash
set -e

APP_NAME="EZCompleteUI"
STAGED_APP=".theos/_/Applications/${APP_NAME}.app"
STAGED_PLIST="${STAGED_APP}/Info.plist"
SAVED_APP="/tmp/${APP_NAME}_patched.app"
BUILD_MODE="${1:-debug}"
export XDG_CACHE_HOME="${PWD}/.cache"
mkdir -p "${XDG_CACHE_HOME}/clang/ModuleCache"

# Local builds are deliberately Debug by default so the developer keeps the
# in-app diagnostics and debug-only tools. A public-facing artifact must be
# requested explicitly: ./build.sh release
case "${BUILD_MODE}" in
    debug)
        MAKE_BUILD_ARGS=(FINALPACKAGE=0 DEBUG=1 debug=1)
        ;;
    release)
        MAKE_BUILD_ARGS=(FINALPACKAGE=1 DEBUG=0 debug=0)
        ;;
    *)
        echo "Usage: ./build.sh [debug|release]" >&2
        exit 64
        ;;
esac
echo "==> Build mode: ${BUILD_MODE}"

# IPA files do not carry Theos's useful +debug package suffix. Put the bundle
# version and requested build mode directly in the filename so GitHub assets
# are unambiguous at a glance.
VERSION=$(python3 - <<'PY'
import plistlib
with open('Resources/Info.plist', 'rb') as f:
    print(plistlib.load(f).get('CFBundleShortVersionString', '1.0'))
PY
)
IPA_NAME="${APP_NAME}-${VERSION}-${BUILD_MODE}.ipa"

# ─────────────────────────────────────────────────────────────────────────────
# patch_plist <path>
# ─────────────────────────────────────────────────────────────────────────────
patch_plist() {
    local target="$1"
    echo "  Patching: ${target}"
    python3 - "${target}" <<'PYEOF'
import plistlib, sys
path = sys.argv[1]
try:
    with open(path, 'rb') as f:
        d = plistlib.load(f)
except Exception as e:
    print(f"ERROR reading plist: {e}", file=sys.stderr)
    sys.exit(1)
d["NSMicrophoneUsageDescription"] = "EZCompleteAI uses the microphone for voice dictation."
d["NSSpeechRecognitionUsageDescription"] = "EZCompleteAI uses speech recognition to transcribe your voice."
d["NSDocumentsFolderUsageDescription"] = "EZCompleteAI needs access to your files so you can attach documents, images, and audio to your chats."
d['UIFileSharingEnabled'] = True
d['LSSupportsOpeningDocumentsInPlace'] = True
# UISupportsDocumentBrowser = True breaks UIDocumentPickerViewController on iOS 15 — remove it
d.pop('UISupportsDocumentBrowser', None)
with open(path, 'wb') as f:
    plistlib.dump(d, f)
keys = [k for k in d if 'Usage' in k]
print(f"  Injected {len(keys)} key(s): {keys}")
assert 'NSMicrophoneUsageDescription' in d
assert 'NSSpeechRecognitionUsageDescription' in d
assert 'NSDocumentsFolderUsageDescription' in d
assert d.get('UIFileSharingEnabled') == True
assert 'UISupportsDocumentBrowser' not in d, "UISupportsDocumentBrowser must be removed"
PYEOF
}

# ─────────────────────────────────────────────────────────────────────────────
# slim_bundle <app-dir>
#
# Shave ~1.5 MB off the .deb/IPA without touching the repo assets or the
# Xcode/App Store build: recompress the staged bundle's oversized art and
# the one uncompressed PCM sample. Dimensions never change for slot/picker
# art (JPEG quality 82 at the same size is indistinguishable at reel/card
# size); the 450px home-button PNGs render at icon size, so 270px is still
# full @3x. engine-rev.caf is 2.2 s of stereo float PCM (780 KB) — the same
# sample as AAC in a .caf container is ~35 KB and AVAudioPlayer reads it
# identically. Every step is fail-soft: a file that does not shrink, or a
# tool that is missing, leaves the original bytes in place.
# ─────────────────────────────────────────────────────────────────────────────
slim_bundle() {
    local app="$1"
    echo "  Slimming staged bundle..."
    python3 - "${app}" <<'PYEOF'
import base64, os, stat, subprocess, sys, tempfile

app = sys.argv[1]
saved = 0

def run(cmd):
    return subprocess.run(cmd, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0

def shrink(path, produce):
    """produce(tmp_path) writes a candidate; keep it only if smaller."""
    global saved
    try:
        before = os.path.getsize(path)
        mode = stat.S_IMODE(os.stat(path).st_mode)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path),
                                   suffix=os.path.splitext(path)[1])
    except Exception:
        return False
    os.close(fd)
    try:
        if produce(tmp) and 0 < os.path.getsize(tmp) < before:
            # mkstemp creates 0600; the .deb repacks root-owned, so a
            # slimmed file keeping that mode is unreadable by the app
            # (mobile). Restore the staged file's original mode.
            os.chmod(tmp, mode)
            os.replace(tmp, path)
            saved += before - os.path.getsize(path)
            return True
    except Exception:
        pass
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)
    return False

for root, _dirs, files in os.walk(app):
    for name in files:
        path = os.path.join(root, name)
        lower = name.lower()
        if lower.endswith('.b64'):
            # Bundled art rides as base64 text; only recompress JPEG
            # payloads (PNG payloads carry real alpha — leave them).
            try:
                raw = base64.b64decode(open(path, 'rb').read())
            except Exception:
                continue
            if len(raw) <= 45000 or not raw.startswith(b'\xff\xd8'):
                continue
            def produce(tmp, raw=raw):
                src = tmp + '.jpg'
                try:
                    open(src, 'wb').write(raw)
                    out = tmp + '.out.jpg'
                    if not run(['sips', '-s', 'format', 'jpeg',
                                '-s', 'formatOptions', '82', src,
                                '--out', out]):
                        return False
                    data = open(out, 'rb').read()
                    if len(data) >= len(raw) * 0.92:
                        return False
                    open(tmp, 'wb').write(base64.b64encode(data))
                    return True
                finally:
                    for extra in (src, tmp + '.out.jpg'):
                        if os.path.exists(extra):
                            os.remove(extra)
            shrink(path, produce)
        elif lower.endswith('.png') and 'appicon' not in lower \
                and lower not in ('heart.png', 'ezcoin.png'):
            # Home-screen button art: 450px sources shown at icon size.
            def produce(tmp, path=path):
                return run(['sips', '-Z', '270', path, '--out', tmp])
            shrink(path, produce)
        elif lower == 'engine-rev.caf':
            def produce(tmp, path=path):
                return (run(['afconvert', '-f', 'caff', '-d', 'aac',
                             '-b', '128000', path, tmp])
                        or run(['afconvert', '-f', 'caff', '-d', 'aac@44100',
                                '-b', '128000', path, tmp]))
            shrink(path, produce)

print(f"  Slimmed staged bundle by {saved} bytes")
PYEOF
}

# ─────────────────────────────────────────────────────────────────────────────
# 1. Compile + stage
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "==> [1/5] Compiling..."
make clean && make stage "${MAKE_BUILD_ARGS[@]}"

# ─────────────────────────────────────────────────────────────────────────────
# 2. Patch staged plist
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "==> [2/5] Patching Info.plist..."
patch_plist "${STAGED_PLIST}"
slim_bundle "${STAGED_APP}"

# ─────────────────────────────────────────────────────────────────────────────
# 3. Save a copy of the patched app BEFORE make package wipes staging
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "==> [3/5] Saving patched app bundle..."
rm -rf "${SAVED_APP}"
cp -r "${STAGED_APP}" "${SAVED_APP}"
echo "  Saved to ${SAVED_APP}"

# ─────────────────────────────────────────────────────────────────────────────
# 4. Build IPA from saved patched app
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "==> [4/5] Building IPA..."
rm -rf Payload
mkdir -p Payload
cp -r "${SAVED_APP}" "Payload/${APP_NAME}.app"
# zip updates an existing archive but does not remove files that disappeared
# from Payload.  Start fresh so an old case-variant such as
# en.lproj/localizable.strings cannot survive alongside Localizable.strings.
rm -f "${IPA_NAME}"
zip -r9 "${IPA_NAME}" Payload > /dev/null
if unzip -Z1 "${IPA_NAME}" | grep -qx "Payload/${APP_NAME}.app/en.lproj/localizable.strings"; then
    echo "ERROR: stale en.lproj/localizable.strings found in IPA"
    exit 1
fi
rm -rf Payload
echo "  ${IPA_NAME} ready"

# ─────────────────────────────────────────────────────────────────────────────
# 5. Build .deb
#
# make package re-stages and overwrites .theos/_/ — that's fine now because
# we already have our patched copy in /tmp. After make package produces the
# deb, we extract it with dpkg-deb, swap in our patched app, rebuild with
# dpkg-deb --build which produces a guaranteed-valid Debian archive.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "==> [5/5] Building .deb..."
make package "${MAKE_BUILD_ARGS[@]}"

DEB=$(ls -t packages/*.deb 2>/dev/null | head -1)
if [ -z "${DEB}" ]; then
    echo "ERROR: No .deb found in packages/ after make package"
    exit 1
fi
echo "  Theos built: ${DEB}"
echo "  Repacking with patched plist..."

WORK="$(mktemp -d)"
trap "rm -rf '${WORK}'" EXIT

# Extract the full deb contents using dpkg-deb (reliable, no ar needed)
DEB_ROOT="${WORK}/deb_root"
mkdir -p "${DEB_ROOT}"
dpkg-deb --extract "${DEB}" "${DEB_ROOT}"
dpkg-deb --control "${DEB}" "${DEB_ROOT}/DEBIAN"

# Rootless jailbreaks (Dopamine, palera1n) install to /var/jb/Applications
# Remove any /Applications path Theos may have staged and use correct rootless path
rm -rf "${DEB_ROOT}/Applications"
rm -rf "${DEB_ROOT}/var/jb/Applications/${APP_NAME}.app"
mkdir -p "${DEB_ROOT}/var/jb/Applications"
cp -r "${SAVED_APP}" "${DEB_ROOT}/var/jb/Applications/${APP_NAME}.app"

# Make sure DEBIAN scripts are executable
chmod 755 "${DEB_ROOT}/DEBIAN/"* 2>/dev/null || true

# Verify plist is patched inside deb root before repacking
echo "  Verifying plist in deb root..."
python3 << PYEOF
import plistlib, sys
path = "${DEB_ROOT}/var/jb/Applications/${APP_NAME}.app/Info.plist"
with open(path, 'rb') as f:
    d = plistlib.load(f)
mic    = d.get('NSMicrophoneUsageDescription', 'MISSING')
speech = d.get('NSSpeechRecognitionUsageDescription', 'MISSING')
docs   = d.get('NSDocumentsFolderUsageDescription', 'MISSING')
print(f"  Mic:    {mic[:60]}")
print(f"  Speech: {speech[:60]}")
print(f"  Docs:   {docs[:60]}")
if mic == 'MISSING' or speech == 'MISSING':
    print("ERROR: keys missing from deb root plist!", file=sys.stderr)
    sys.exit(1)
PYEOF

# Rebuild with dpkg-deb — always produces a valid Debian binary archive
# Explicit xz: dpkg-deb's default compression varies by host, and the
# gzip default on some setups costs ~0.5 MB over xz on this bundle.
dpkg-deb --build -Zxz -z9 --root-owner-group "${DEB_ROOT}" "${DEB}"
echo "  ${DEB} ready"

# Final validation
echo "  Validating deb..."
dpkg-deb --info "${DEB}" | grep -E "Package|Version|Architecture|Installed-Size" | sed 's/^/    /'

# ─────────────────────────────────────────────────────────────────────────────
# Cleanup + Summary
# ─────────────────────────────────────────────────────────────────────────────
rm -rf "${SAVED_APP}"

VERSION=$(python3 <<'PY'
import pathlib, plistlib, sys

def try_plist(path):
    try:
        with open(path, 'rb') as f:
            d = plistlib.load(f)
    except Exception:
        return False
    version = d.get('CFBundleShortVersionString')
    if version:
        print(version)
        return True
    return False

if try_plist('Resources/Info.plist'):
    sys.exit(0)

control = pathlib.Path('control')
if control.exists():
    for line in control.read_text().splitlines():
        if line.startswith('Version:'):
            print(line.split(':', 1)[1].strip())
            sys.exit(0)

print('1.0')
PY
)

echo ""
echo "╔══════════════════════════════════════════════════════╗"
printf  "║  Build Complete  v%-35s║\n" "${VERSION}"
echo "╠══════════════════════════════════════════════════════╣"
printf  "║  IPA  %-47s║\n" "${IPA_NAME}"
printf  "║  DEB  %-47s║\n" "${DEB}"
echo "╚══════════════════════════════════════════════════════╝"
