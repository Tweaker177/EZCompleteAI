#!/bin/bash
set -e

APP_NAME="EZCompleteUI"
STAGED_APP=".theos/_/Applications/${APP_NAME}.app"
STAGED_PLIST="${STAGED_APP}/Info.plist"
SAVED_APP="/tmp/${APP_NAME}_patched.app"
export XDG_CACHE_HOME="${PWD}/.cache"
mkdir -p "${XDG_CACHE_HOME}/clang/ModuleCache"

# Usage:
#   ./build.sh [debug|release]           full build from a clean tree
#   ./build.sh [debug|release] resume    pick up where the last attempt
#                                        stopped: finished steps are
#                                        skipped, and compiling (if it is
#                                        still needed) is incremental --
#                                        make only rebuilds the files
#                                        that changed or never finished,
#                                        because resume never runs
#                                        `make clean`
#   ./build.sh [debug|release] package   never compile; just rebuild the
#                                        IPA/.deb from the app bundle the
#                                        last attempt already produced
#
# Resume/package work even for an attempt made before this script learned
# to checkpoint: what is already on disk (saved app, staged app, a valid
# IPA) is inspected and only the missing steps run. A checkpoint file
# (.cache/build-resume.state) records mode/step for attempts from now on,
# so a debug bundle is never silently packaged as a release one.
#
# Local builds are deliberately Debug by default so the developer keeps the
# in-app diagnostics and debug-only tools. A public-facing artifact must be
# requested explicitly: ./build.sh release
BUILD_MODE="debug"
MODE_EXPLICIT=0
RESUME=0
PACKAGE_ONLY=0
for arg in "$@"; do
    case "${arg}" in
        debug|release)
            BUILD_MODE="${arg}"
            MODE_EXPLICIT=1
            ;;
        resume)
            RESUME=1
            ;;
        package|package-only|repackage)
            RESUME=1
            PACKAGE_ONLY=1
            ;;
        clean)
            RESUME=0
            PACKAGE_ONLY=0
            ;;
        *)
            echo "Usage: ./build.sh [debug|release] [resume|package]" >&2
            exit 64
            ;;
    esac
done
case "${BUILD_MODE}" in
    debug)
        MAKE_BUILD_ARGS=(FINALPACKAGE=0 DEBUG=1 debug=1)
        ;;
    release)
        MAKE_BUILD_ARGS=(FINALPACKAGE=1 DEBUG=0 debug=0)
        ;;
esac
echo "==> Build mode: ${BUILD_MODE}$([ "${PACKAGE_ONLY}" = 1 ] && echo ' (package only, no compile)' || ([ "${RESUME}" = 1 ] && echo ' (resume)'))"

STATE_FILE="${XDG_CACHE_HOME}/build-resume.state"
CURRENT_STEP="starting"
on_failure() {
    local status=$?
    echo "" >&2
    echo "==> Build stopped during: ${CURRENT_STEP}" >&2
    df -h . /tmp 2>/dev/null | sed 's/^/    /' >&2 || true
    if [ "${PACKAGE_ONLY}" = 1 ]; then
        echo "==> Fix the cause, then rerun: ./build.sh ${BUILD_MODE} package" >&2
    else
        echo "==> Fix the cause, then rerun: ./build.sh ${BUILD_MODE} resume" >&2
        echo "    (resume skips finished steps and recompiles only what changed)" >&2
    fi
    exit "${status}"
}
trap on_failure ERR

# Checkpoint: mode + furthest completed step (staged|saved|ipa|deb).
STATE_MODE=""
STATE_STEP=""
if [ -f "${STATE_FILE}" ]; then
    STATE_MODE=$(sed -n 's/^mode=//p' "${STATE_FILE}" | head -1)
    STATE_STEP=$(sed -n 's/^step=//p' "${STATE_FILE}" | head -1)
fi
write_state() {
    mkdir -p "$(dirname "${STATE_FILE}")"
    printf 'mode=%s\nstep=%s\n' "${BUILD_MODE}" "$1" > "${STATE_FILE}" 2>/dev/null || true
}
if [ "${RESUME}" = 0 ]; then
    rm -f "${STATE_FILE}"
    STATE_MODE=""
    STATE_STEP=""
fi

# clone_copy <src> <dst>: APFS clone when possible (near-zero extra disk,
# which matters when the last attempt died for lack of room), plain copy
# otherwise.
clone_copy() {
    rm -rf "$2"
    cp -Rc "$1" "$2" 2>/dev/null || { rm -rf "$2"; cp -r "$1" "$2"; }
}

# app_usable <app-dir> [patched]: bundle has a non-empty executable and a
# readable Info.plist; with "patched", the injected usage keys must be in.
app_usable() {
    python3 - "$1" "${APP_NAME}" "${2:-}" <<'PYEOF'
import os, plistlib, sys
app, name, patched = sys.argv[1], sys.argv[2], sys.argv[3]
exe = os.path.join(app, name)
if not (os.path.isfile(exe) and os.path.getsize(exe) > 0):
    sys.exit(1)
try:
    with open(os.path.join(app, 'Info.plist'), 'rb') as f:
        d = plistlib.load(f)
except Exception:
    sys.exit(1)
if patched and 'NSMicrophoneUsageDescription' not in d:
    sys.exit(1)
PYEOF
}

# sources_newer_than <file>: any source/resource/Makefile input touched
# after <file> (the linked executable) means the bundle on disk no longer
# matches the tree, so resume must let make rebuild what changed.
sources_newer_than() {
    python3 - "$1" <<'PYEOF'
import os, sys
try:
    stamp = os.path.getmtime(sys.argv[1])
except OSError:
    sys.exit(0)
skip = {'.theos', '.cache', '.git', 'Payload', 'packages'}
for root, dirs, files in os.walk('.'):
    dirs[:] = [d for d in dirs if d not in skip]
    for name in files:
        if name in ('Makefile', 'control', 'ent.plist', 'build.sh',
                    'EZCompleteUI.entitlements') or \
                name.endswith(('.m', '.h', '.c', '.png', '.jpg',
                               '.jpeg', '.b64')) or \
                '.b64.part' in name or \
                root.startswith('./Resources') or \
                root.startswith('./ShareExtension'):
            try:
                if os.path.getmtime(os.path.join(root, name)) > stamp:
                    sys.exit(0)
            except OSError:
                pass
sys.exit(1)
PYEOF
}

# same_file_count <a> <b>: a saved copy interrupted by a full disk has
# fewer files than the staged bundle it was copied from, or the same
# count with a file truncated mid-copy -- compare total bytes too.
same_file_count() {
    python3 - "$1" "$2" <<'PYEOF'
import os, sys
def totals(root):
    count = size = 0
    for dirpath, _dirs, files in os.walk(root):
        for name in files:
            try:
                size += os.path.getsize(os.path.join(dirpath, name))
                count += 1
            except OSError:
                pass
    return count, size
sys.exit(0 if totals(sys.argv[1]) == totals(sys.argv[2]) else 1)
PYEOF
}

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
# 1-3. Compile + stage, patch, save -- or skip whatever already finished
#
# Decision, in order:
#   * A usable saved app (patched, complete, sources untouched since it
#     was linked, same mode) means compilation already succeeded: go
#     straight to packaging. This is the ran-out-of-room case.
#   * Otherwise compile. A full build cleans first; resume does not, so
#     make's own dependency tracking recompiles only changed/unfinished
#     files and relinks -- a compile error fixed in one file does not
#     rebuild the other two hundred.
#   * package mode never compiles: with no usable bundle it stops and
#     says so instead of silently starting a compile.
# ─────────────────────────────────────────────────────────────────────────────
SKIP_COMPILE=0
if [ "${RESUME}" = 1 ] && app_usable "${SAVED_APP}" patched; then
    if [ "${PACKAGE_ONLY}" = 1 ]; then
        # Package mode never compiles, so every mismatch below is a
        # warning here instead of a reason to rebuild.
        if [ -n "${STATE_MODE}" ] && [ "${STATE_MODE}" != "${BUILD_MODE}" ]; then
            echo "==> WARNING: saved app is a ${STATE_MODE} build, packaging as ${BUILD_MODE} anyway."
        elif [ -z "${STATE_MODE}" ] && [ "${MODE_EXPLICIT}" = 1 ]; then
            echo "==> WARNING: no checkpoint, so the saved app's mode cannot be"
            echo "    verified; packaging it as ${BUILD_MODE} as requested."
        fi
        if sources_newer_than "${SAVED_APP}/${APP_NAME}"; then
            echo "==> WARNING: sources changed since the saved app was built;"
            echo "    packaging it as-is because package mode never compiles."
        fi
        SKIP_COMPILE=1
    elif [ -n "${STATE_MODE}" ] && [ "${STATE_MODE}" != "${BUILD_MODE}" ]; then
        echo "==> Saved app is a ${STATE_MODE} build, not ${BUILD_MODE}; recompiling incrementally."
    elif [ -z "${STATE_MODE}" ] && [ "${MODE_EXPLICIT}" = 1 ]; then
        # No checkpoint (attempt predates checkpointing) and a mode was
        # named: cannot prove the saved bundle is that mode, so let make
        # decide incrementally rather than package the wrong flavor.
        echo "==> No checkpoint for the saved app; verifying ${BUILD_MODE} incrementally."
    elif sources_newer_than "${SAVED_APP}/${APP_NAME}"; then
        if [ "${PACKAGE_ONLY}" = 1 ]; then
            echo "==> WARNING: sources changed since the saved app was built;"
            echo "    packaging it as-is because package mode never compiles."
            SKIP_COMPILE=1
        else
            echo "==> Sources changed since the saved app was built; recompiling what changed."
        fi
    elif app_usable "${STAGED_APP}" && ! same_file_count "${SAVED_APP}" "${STAGED_APP}"; then
        echo "==> Saved app looks like an interrupted copy; rebuilding it (incremental stage)."
    else
        SKIP_COMPILE=1
    fi
fi

if [ "${SKIP_COMPILE}" = 1 ]; then
    echo ""
    echo "==> [1-3/5] Compilation already finished -- reusing ${SAVED_APP}"
elif [ "${PACKAGE_ONLY}" = 1 ] && app_usable "${STAGED_APP}"; then
    # Staged but never saved (died between stage and save): patch/slim/
    # save the existing bundle, still without compiling.
    echo ""
    echo "==> [1/5] Package only -- reusing staged bundle, no compile."
    CURRENT_STEP="patching Info.plist"
    echo ""
    echo "==> [2/5] Patching Info.plist..."
    patch_plist "${STAGED_PLIST}"
    slim_bundle "${STAGED_APP}"
    CURRENT_STEP="saving patched app bundle"
    echo ""
    echo "==> [3/5] Saving patched app bundle..."
    clone_copy "${STAGED_APP}" "${SAVED_APP}"
    echo "  Saved to ${SAVED_APP}"
    write_state saved
elif [ "${PACKAGE_ONLY}" = 1 ]; then
    echo "ERROR: package mode needs an already-built app bundle, and neither" >&2
    echo "  ${SAVED_APP} nor ${STAGED_APP} is usable." >&2
    echo "  Run ./build.sh ${BUILD_MODE} resume to compile incrementally first." >&2
    exit 1
else
    echo ""
    if [ "${RESUME}" = 1 ]; then
        CURRENT_STEP="compiling (incremental)"
        echo "==> [1/5] Compiling incrementally (no make clean)..."
        make stage "${MAKE_BUILD_ARGS[@]}"
    else
        CURRENT_STEP="compiling (clean)"
        echo "==> [1/5] Compiling..."
        make clean && make stage "${MAKE_BUILD_ARGS[@]}"
    fi
    write_state staged

    CURRENT_STEP="patching Info.plist"
    echo ""
    echo "==> [2/5] Patching Info.plist..."
    patch_plist "${STAGED_PLIST}"
    slim_bundle "${STAGED_APP}"

    # Save a copy of the patched app BEFORE make package wipes staging
    CURRENT_STEP="saving patched app bundle"
    echo ""
    echo "==> [3/5] Saving patched app bundle..."
    clone_copy "${STAGED_APP}" "${SAVED_APP}"
    echo "  Saved to ${SAVED_APP}"
    write_state saved
fi

# ─────────────────────────────────────────────────────────────────────────────
# 4. Build IPA from saved patched app
# ─────────────────────────────────────────────────────────────────────────────
echo ""
CURRENT_STEP="building IPA"
# A valid IPA from the previous attempt (checkpoint says so, or it is
# newer than the saved bundle and passes a zip integrity test) is kept;
# a partial zip from a full disk fails the test and is rebuilt. The new
# archive is written beside the old one and moved into place only when
# complete, so a failed zip never destroys a good IPA.
IPA_DONE=0
if [ "${SKIP_COMPILE}" = 1 ] && [ -f "${IPA_NAME}" ] \
        && unzip -tqq "${IPA_NAME}" > /dev/null 2>&1 \
        && unzip -Z1 "${IPA_NAME}" | grep -qx "Payload/${APP_NAME}.app/Info.plist"; then
    if [ "${STATE_STEP}" = "ipa" ] || [ "${STATE_STEP}" = "deb" ] \
            || [ "${IPA_NAME}" -nt "${SAVED_APP}/${APP_NAME}" ]; then
        IPA_DONE=1
    fi
fi
if [ "${IPA_DONE}" = 1 ]; then
    echo "==> [4/5] IPA already built -- keeping ${IPA_NAME}"
else
    echo "==> [4/5] Building IPA..."
    rm -rf Payload
    mkdir -p Payload
    clone_copy "${SAVED_APP}" "Payload/${APP_NAME}.app"
    # zip updates an existing archive but does not remove files that disappeared
    # from Payload.  Start fresh so an old case-variant such as
    # en.lproj/localizable.strings cannot survive alongside Localizable.strings.
    rm -f "${IPA_NAME}.partial"
    zip -r9 "${IPA_NAME}.partial" Payload > /dev/null
    if unzip -Z1 "${IPA_NAME}.partial" | grep -qx "Payload/${APP_NAME}.app/en.lproj/localizable.strings"; then
        echo "ERROR: stale en.lproj/localizable.strings found in IPA"
        exit 1
    fi
    mv -f "${IPA_NAME}.partial" "${IPA_NAME}"
    rm -rf Payload
    echo "  ${IPA_NAME} ready"
fi
write_state ipa

# ─────────────────────────────────────────────────────────────────────────────
# 5. Build .deb
#
# make package re-stages and overwrites .theos/_/ — that's fine now because
# we already have our patched copy in /tmp. After make package produces the
# deb, we extract it with dpkg-deb, swap in our patched app, rebuild with
# dpkg-deb --build which produces a guaranteed-valid Debian archive.
# ─────────────────────────────────────────────────────────────────────────────
echo ""
CURRENT_STEP="building .deb (make package)"
echo "==> [5/5] Building .deb..."
WORK="$(mktemp -d)"
trap "rm -rf '${WORK}'" EXIT
DEB_ROOT="${WORK}/deb_root"
mkdir -p "${DEB_ROOT}"
if [ "${PACKAGE_ONLY}" = 1 ]; then
    # Package mode never compiles, and make package re-stages and
    # recompiles anything stale -- it could do a full compile, or
    # fail on one, despite a usable saved app. The staged app was
    # discarded for the saved copy anyway; only the control
    # metadata is needed, and it is right here.
    mkdir -p packages "${DEB_ROOT}/DEBIAN"
    cp control "${DEB_ROOT}/DEBIAN/control"
    DEB="packages/$(python3 - <<'PY'
fields = {}
for line in open('control'):
    if ': ' in line:
        key, value = line.rstrip('\n').split(': ', 1)
        fields.setdefault(key, value)
print('%s_%s_%s.deb' % (fields.get('Package', 'ezcompleteui'),
                        fields.get('Version', '1.0'),
                        fields.get('Architecture', 'iphoneos-arm64')))
PY
)"
    echo "  Package only: building ${DEB} from the saved app, no make."
else
    # make package re-stages from the existing objects; it does not
    # recompile anything that is already built, in resume and full
    # builds alike.
    make package "${MAKE_BUILD_ARGS[@]}"
    DEB=$(ls -t packages/*.deb 2>/dev/null | head -1)
    if [ -z "${DEB}" ]; then
        echo "ERROR: No .deb found in packages/ after make package"
        exit 1
    fi
    echo "  Theos built: ${DEB}"
    # Extract the full deb contents using dpkg-deb (reliable, no ar needed)
    dpkg-deb --extract "${DEB}" "${DEB_ROOT}"
    dpkg-deb --control "${DEB}" "${DEB_ROOT}/DEBIAN"
fi
echo "  Repacking with patched plist..."
CURRENT_STEP="repacking .deb"

# Rootless jailbreaks (Dopamine, palera1n) install to /var/jb/Applications
# Remove any /Applications path Theos may have staged and use correct rootless path
rm -rf "${DEB_ROOT}/Applications"
rm -rf "${DEB_ROOT}/var/jb/Applications/${APP_NAME}.app"
mkdir -p "${DEB_ROOT}/var/jb/Applications"
clone_copy "${SAVED_APP}" "${DEB_ROOT}/var/jb/Applications/${APP_NAME}.app"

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
CURRENT_STEP="repacking .deb"
dpkg-deb --build -Zxz -z9 --root-owner-group "${DEB_ROOT}" "${DEB}.partial"
mv -f "${DEB}.partial" "${DEB}"
echo "  ${DEB} ready"
write_state deb

# Final validation
echo "  Validating deb..."
dpkg-deb --info "${DEB}" | grep -E "Package|Version|Architecture|Installed-Size" | sed 's/^/    /'

# ─────────────────────────────────────────────────────────────────────────────
# Cleanup + Summary
# ─────────────────────────────────────────────────────────────────────────────
rm -rf "${SAVED_APP}"
rm -f "${STATE_FILE}"
trap - ERR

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
