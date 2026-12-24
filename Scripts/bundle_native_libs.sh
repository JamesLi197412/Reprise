#!/usr/bin/env bash
set -euo pipefail

# Bundles libmpv and all transitive non-system dynamic libraries into Reprise.app/Contents/Frameworks,
# rewrites all install names on EVERY Mach-O binary in Contents/MacOS/ (including Reprise.debug.dylib)
# and Contents/Frameworks/ to @executable_path/../Frameworks and @loader_path, strips Homebrew rpaths,
# verifies zero /opt/homebrew or /usr/local references remain, records version/checksum/license manifests,
# and signs embedded libraries with the matching Team ID / Xcode signing identity.
#
# Usage:
#   Standalone:   ./Scripts/bundle_native_libs.sh /path/to/Reprise.app [CODESIGN_IDENTITY]
#   Xcode phase:  ./Scripts/bundle_native_libs.sh --xcode-build-phase "${TARGET_BUILD_DIR}/${WRAPPER_NAME}"

XCODE_BUILD_PHASE=0
if [[ "${1:-}" == "--xcode-build-phase" ]]; then
  XCODE_BUILD_PHASE=1
  shift
fi

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 [--xcode-build-phase] /path/to/Reprise.app [CODESIGN_IDENTITY]" >&2
  exit 1
fi

APP_BUNDLE="$1"
if [[ $XCODE_BUILD_PHASE -eq 1 ]]; then
  if [[ "${CODE_SIGNING_ALLOWED:-YES}" == "NO" ]]; then
    SIGN_IDENTITY=""
  else
    SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
  fi
else
  SIGN_IDENTITY="${2:--}"
fi

MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
FRAMEWORKS_DIR="$APP_BUNDLE/Contents/Frameworks"
RESOURCES_DIR="$APP_BUNDLE/Contents/Resources"

if [[ ! -d "$MACOS_DIR" ]]; then
  echo "Error: Contents/MacOS directory not found in $APP_BUNDLE" >&2
  exit 1
fi

mkdir -p "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

echo "==> Embedding native libraries (libmpv & FFmpeg) into $APP_BUNDLE..."

# Ensure Homebrew & system tools are reachable when invoked from Xcode's minimal PATH.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:${PATH:-}"

python3 - "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR" << 'PYEOF'
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
from collections import deque

macos_dir = os.path.abspath(sys.argv[1])
frameworks_dir = os.path.abspath(sys.argv[2])
resources_dir = os.path.abspath(sys.argv[3])

SEARCH_PREFIXES = ("/opt/homebrew", "/usr/local")
MACHO_MAGICS = {
    0xFEEDFACE, 0xCEFAEDFE,  # 32-bit
    0xFEEDFACF, 0xCFFAEDFE,  # 64-bit
    0xCAFEBABE, 0xBEBAFECA,  # Fat
}

def is_macho(path: str) -> bool:
    if not os.path.isfile(path) or os.path.islink(path):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(4)
        if len(hdr) < 4:
            return False
        magic = struct.unpack(">I", hdr)[0]
        return magic in MACHO_MAGICS
    except OSError:
        return False

def is_non_system(path: str) -> bool:
    return any(path.startswith(p) for p in SEARCH_PREFIXES)

def otool_deps(binary_path: str):
    out = subprocess.check_output(["otool", "-L", binary_path], text=True)
    deps = []
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" (")[0]
        if dep:
            deps.append(dep)
    return deps

def resolve_dep(dep: str, parent_dir: str) -> str:
    if dep.startswith("@loader_path/"):
        cand = os.path.normpath(os.path.join(parent_dir, dep[len("@loader_path/"):]))
        if os.path.exists(cand):
            return cand
    if dep.startswith("@executable_path/../Frameworks/"):
        name = dep[len("@executable_path/../Frameworks/"):]
        for base in (frameworks_dir, "/opt/homebrew/lib", "/usr/local/lib"):
            cand = os.path.join(base, name)
            if os.path.exists(cand):
                return cand
    if dep.startswith("@rpath/"):
        name = dep[len("@rpath/"):]
        for base in (frameworks_dir, "/opt/homebrew/lib", "/usr/local/lib", parent_dir):
            cand = os.path.join(base, name)
            if os.path.exists(cand):
                return cand
    return dep

# Discover ALL Mach-O binaries in Contents/MacOS/ (Reprise, Reprise.debug.dylib, __preview.dylib, etc.)
macos_binaries = sorted(
    os.path.join(macos_dir, name)
    for name in os.listdir(macos_dir)
    if is_macho(os.path.join(macos_dir, name))
)
if not macos_binaries:
    print(f"ERROR: No Mach-O binaries found in {macos_dir}", file=sys.stderr)
    sys.exit(1)

print(f"Inspecting Mach-O binaries: {[os.path.basename(b) for b in macos_binaries]}")

copied = {}  # basename -> dest_path
newly_copied_or_modified = []
queue = deque()

# Seed BFS with non-system dependencies of every binary in Contents/MacOS/
for bin_path in macos_binaries:
    for dep in otool_deps(bin_path):
        resolved = resolve_dep(dep, "/opt/homebrew/lib")
        if is_non_system(dep) or is_non_system(resolved):
            queue.append((dep, os.path.realpath(resolved)))

while queue:
    orig_dep, real_path = queue.popleft()
    if not os.path.exists(real_path):
        continue
    base = os.path.basename(orig_dep) if not orig_dep.startswith("@") else os.path.basename(real_path)
    if base in copied:
        continue

    dest = os.path.join(frameworks_dir, base)
    needs_copy = True
    if os.path.exists(dest):
        # Fast incremental check: skip recopying if already relocated and at least as new as the Homebrew source.
        try:
            if os.path.getmtime(dest) >= os.path.getmtime(real_path):
                existing_deps = otool_deps(dest)
                if not any(is_non_system(d) for d in existing_deps):
                    needs_copy = False
        except OSError:
            needs_copy = True

    if needs_copy:
        shutil.copy2(real_path, dest)
        os.chmod(dest, 0o755)
        newly_copied_or_modified.append(dest)

    copied[base] = dest

    # Traverse children from original real_path so transitive Homebrew paths are always found.
    for child in otool_deps(real_path):
        if child == orig_dep or os.path.basename(child) == base:
            continue
        child_resolved = resolve_dep(child, os.path.dirname(real_path))
        if is_non_system(child) or is_non_system(child_resolved):
            queue.append((child, os.path.realpath(child_resolved)))

print(f"Ensured {len(copied)} native dylibs in {frameworks_dir} ({len(newly_copied_or_modified)} newly copied)")

def strip_signature_if_present(binary_path: str) -> None:
    """Strip any existing Mach-O signature before install_name_tool edits load commands,
    preventing spurious 'will invalidate the code signature' warnings prior to re-signing."""
    load_cmds = subprocess.check_output(["otool", "-l", binary_path], text=True)
    if "LC_CODE_SIGNATURE" in load_cmds:
        subprocess.check_call(["codesign", "--remove-signature", binary_path])

# Rewrite all Mach-O binaries in Contents/MacOS/ (including Reprise and Reprise.debug.dylib)
modified_macos_binaries = []
for bin_path in macos_binaries:
    args = []
    for dep in otool_deps(bin_path):
        if is_non_system(dep):
            base = os.path.basename(dep)
            if base in copied:
                args.extend(["-change", dep, f"@executable_path/../Frameworks/{base}"])

    rpath_out = subprocess.check_output(["otool", "-l", bin_path], text=True)
    for bad_rpath in ("/opt/homebrew/lib", "/usr/local/lib"):
        if f"path {bad_rpath} " in rpath_out:
            args.extend(["-delete_rpath", bad_rpath])

    if args:
        strip_signature_if_present(bin_path)
        subprocess.check_call(["install_name_tool", *args, bin_path])
        modified_macos_binaries.append(bin_path)

# Rewrite ID and internal dependencies on newly copied/relocated Frameworks dylibs
for dest in newly_copied_or_modified:
    base = os.path.basename(dest)
    args = ["-id", f"@rpath/{base}"]
    for dep in otool_deps(dest):
        if is_non_system(dep) or dep.startswith("@loader_path/") or dep.startswith("@rpath/"):
            dep_base = os.path.basename(dep)
            if dep_base == base:
                continue
            if dep_base in copied:
                target_ref = f"@loader_path/{dep_base}"
                if dep != target_ref:
                    args.extend(["-change", dep, target_ref])
    strip_signature_if_present(dest)
    subprocess.check_call(["install_name_tool", *args, dest])
    os.utime(dest, None)

# Strict audit: reject ANY remaining /opt/homebrew or /usr/local reference across all Mach-O files!
offenders = []
for target in macos_binaries + list(copied.values()):
    for dep in otool_deps(target):
        if is_non_system(dep):
            offenders.append((os.path.basename(target), dep))

if offenders:
    print("ERROR: Non-relocated developer library paths remain:", file=sys.stderr)
    for t, d in offenders:
        print(f"  {t} -> {d}", file=sys.stderr)
    sys.exit(2)

# Write pinned build manifest (only when newly updated or missing)
manifest_path = os.path.join(resources_dir, "BUILD_MANIFEST.json")
if newly_copied_or_modified or not os.path.exists(manifest_path):
    manifest = {
        "app": "Reprise",
        "architecture": "arm64",
        "bundled_libraries": []
    }
    for base, dest in sorted(copied.items()):
        h = hashlib.sha256()
        with open(dest, "rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        manifest["bundled_libraries"].append({
            "name": base,
            "sha256": h.hexdigest(),
            "size_bytes": os.path.getsize(dest)
        })
    with open(manifest_path, "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=2)

notices_path = os.path.join(resources_dir, "THIRD_PARTY_NOTICES.txt")
if not os.path.exists(notices_path):
    with open(notices_path, "w", encoding="utf-8") as f:
        f.write("""Reprise Third-Party Dependency Notices
======================================
1. libmpv (mpv 0.42.0) — GPL-2.0-or-later / LGPL-2.1-or-later (depends on build configuration).
2. FFmpeg (libavformat, libavcodec, libavfilter, libswresample, libavutil) — GPL/LGPL (review build flags before distribution).
3. libass — ISC License.
4. WebRTC VAD (via libfvad) — BSD-3-Clause License (see Packages/RepriseKit/Sources/CWebRTCVAD/LICENSE).
5. RNNoise neural speech denoising model (reprise_rnnoise.rnnn / rnnoise-models sh.rnnn) — BSD-3-Clause License.

IMPORTANT: Before commercial or Mac App Store distribution, inspect BUILD_MANIFEST.json and all
transitive binary dependencies against your target license configuration.
""")

print(f"Verified 0 Homebrew/local references across {len(macos_binaries) + len(copied)} Mach-O binaries.")
PYEOF

# Sign every embedded dylib with the exact Team ID / identity used by Xcode so Hardened Runtime
# Library Validation & App Sandbox accept every framework seamlessly.
if [[ -n "$SIGN_IDENTITY" ]]; then
  TIMESTAMP_ARGS=(--timestamp=none)
  if [[ "$SIGN_IDENTITY" != "-" && "${CONFIGURATION:-Debug}" == "Release" && $XCODE_BUILD_PHASE -eq 0 ]]; then
    TIMESTAMP_ARGS=(--timestamp)
  fi

  # Fast incremental check: skip re-signing unchanged Frameworks when already signed for the active Team ID.
  # Avoid piping codesign into grep -q under pipefail (which triggers SIGPIPE).
  NEEDS_FRAMEWORK_SIGN=1
  if [[ $XCODE_BUILD_PHASE -eq 1 && -n "${DEVELOPMENT_TEAM:-}" && -f "$FRAMEWORKS_DIR/libmpv.2.dylib" ]]; then
    MPV_SIG="$(codesign -dv "$FRAMEWORKS_DIR/libmpv.2.dylib" 2>&1 || true)"
    if [[ "$MPV_SIG" == *"TeamIdentifier=${DEVELOPMENT_TEAM}"* ]]; then
      NEEDS_FRAMEWORK_SIGN=0
      for dylib in "$FRAMEWORKS_DIR"/*.dylib; do
        [[ -f "$dylib" ]] || continue
        DYLIB_SIG="$(codesign -dv "$dylib" 2>&1 || true)"
        if [[ "$DYLIB_SIG" != *"TeamIdentifier=${DEVELOPMENT_TEAM}"* ]]; then
          NEEDS_FRAMEWORK_SIGN=1
          break
        fi
      done
    fi
  fi

  if [[ $NEEDS_FRAMEWORK_SIGN -eq 1 ]]; then
    echo "==> Signing embedded frameworks with identity: $SIGN_IDENTITY..."
    for dylib in "$FRAMEWORKS_DIR"/*.dylib; do
      [[ -f "$dylib" ]] || continue
      codesign --force --sign "$SIGN_IDENTITY" "${TIMESTAMP_ARGS[@]}" "$dylib"
    done
  else
    echo "==> Embedded frameworks already signed for Team ${DEVELOPMENT_TEAM}; skipping re-sign."
  fi

  # Re-sign any auxiliary Mach-O dylib in Contents/MacOS/ (e.g. Reprise.debug.dylib) modified by install_name_tool.
  for aux in "$MACOS_DIR"/*.dylib; do
    [[ -f "$aux" ]] || continue
    codesign --force --sign "$SIGN_IDENTITY" "${TIMESTAMP_ARGS[@]}" "$aux"
  done

  if [[ $XCODE_BUILD_PHASE -eq 0 ]]; then
    codesign --force --sign "$SIGN_IDENTITY" "${TIMESTAMP_ARGS[@]}" "$APP_BUNDLE"
    codesign --verify --deep --strict "$APP_BUNDLE"
  fi
fi

echo "==> Native library bundling complete for $APP_BUNDLE"
