#!/usr/bin/env bash
# Muse Gecko spike CI build (macos-15).
# Stages, each failing loudly with logs preserved:
#   0. diagnose: dump generated Tauri iOS project shape
#   1. build Gecko engine dist (or reuse $GECKO_DIST_DIR)
#   2. build 叠号本体 (Tauri + plugin incl. GeckoView Swift layer)
#   3. merge engine binaries + Helper.appex + ts_ptrace_jit into .app
#   4. ldid fake-sign with private entitlements, zip .tipa, verify
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/app"
REYNARD_DIR="${REYNARD_DIR:-$ROOT/reynard-browser}"
OUT_DIR="$ROOT/dist"
mkdir -p "$OUT_DIR"
# NOTE: do NOT export IPHONEOS_DEPLOYMENT_TARGET before the Gecko
# engine build. Runs #1-#3 all died linking host tools
# (config/host_nsinstall: undefined libc symbols) because that env
# leaks into Mozilla's host-tool compile/link flags. It is set
# only for stage 2 (the Tauri app build) below.
export DIEHAO_SERVER_URL="https://sync.ai2026.loc.cc"
export HOMEBREW_NO_AUTO_UPDATE=1

log() { echo "==[spike] $*"; }

# ---------- stage 1: Gecko dist ----------
# Default: assemble dist from the prebuilt Reynard tipa extracted by
# CI into $ROOT/engine-extract (binaries) + headers copied from the
# firefox submodule source (no engine compile). Set
# BUILD_GECKO_FROM_SOURCE=1 for the old cold-build path.
if [ "${BUILD_GECKO_FROM_SOURCE:-0}" = "1" ]; then
  GECKO_DIST="${GECKO_DIST_DIR:-$REYNARD_DIR/engine/firefox/obj-aarch64-apple-ios/dist}"
  if [ ! -f "$GECKO_DIST/bin/XUL" ]; then
    log "building Gecko engine from source (long; sccache expected)"
    ( cd "$REYNARD_DIR" && env -u IPHONEOS_DEPLOYMENT_TARGET \
        ./tools/development/build-gecko.sh --use-sccache --auto-clobber )
  fi
else
  GECKO_DIST="$ROOT/gecko-dist"
  EXTRACT="$ROOT/engine-extract"
  FF="$REYNARD_DIR/engine/firefox"
  log "assembling Gecko dist from prebuilt tipa in $EXTRACT"
  test -f "$EXTRACT/Frameworks/XUL"
  test -d "$EXTRACT/Frameworks/GeckoView.framework/Frameworks"
  rm -rf "$GECKO_DIST"
  mkdir -p "$GECKO_DIST/bin" "$GECKO_DIST/include/GeckoView"
  # dist/bin = engine resources (chrome/, *.ini, plugin-container...)
  # plus the Mach-O libraries that Reynard ships at Frameworks/ top.
  cp -R "$EXTRACT/Frameworks/GeckoView.framework/Frameworks/." "$GECKO_DIST/bin/"
  for lib in XUL libmozglue.dylib libnss3.dylib libfreebl3.dylib \
             libsoftokn3.dylib liblgpllibs.dylib libmozavcodec.dylib \
             libmozavutil.dylib libgkcodecs.dylib libmozinference.dylib; do
    cp "$EXTRACT/Frameworks/$lib" "$GECKO_DIST/bin/$lib"
  done
  # Headers the plugin actually includes (see GeckoView.h,
  # GeckoRuntimeBridge.mm, WebRequestErrorBridge.mm). Sources are
  # in the firefox submodule after apply-patches.sh has run.
  # Include chain:
  #   GeckoViewSwiftSupport.h includes
  #     <GeckoView/GeckoViewRuntimeSupport.h> (public run #3 died
  #     on exactly that missing header: the umbrella GeckoObjC.h
  #     imports GeckoViewSwiftSupport.h, whose own include was
  #     never staged). IOSBootstrap.h likewise may pull further
  #     GeckoView/* headers. Instead of hand-listing the chain
  #     (runs #7/#3 each died on one more missing header), stage
  #     the two entry headers and then resolve the include
  #     closure from the Reynard/firefox tree below.
  #   nsError.h: <stdint.h>, "mozilla/Likely.h" (mfbt/Likely.h,
  #     no further deps), "ErrorList.h" (configure-generated from
  #     xpcom/base/ErrorList.py; not in the source tree).
  cp "$FF/widget/uikit/GeckoViewSwiftSupport.h" "$GECKO_DIST/include/GeckoView/"
  cp "$FF/toolkit/xre/IOSBootstrap.h" "$GECKO_DIST/include/GeckoView/"
  cp "$FF/xpcom/base/nsError.h" "$GECKO_DIST/include/"
  mkdir -p "$GECKO_DIST/include/mozilla"
  cp "$FF/mfbt/Likely.h" "$GECKO_DIST/include/mozilla/"
  # Resolve <GeckoView/*.h>, <mozilla/*.h> and quoted includes of
  # every staged header, copying each missing header from the
  # Reynard tree (firefox submodule after apply-patches.sh),
  # falling back to the tipa-extracted GeckoView.framework
  # Headers under $EXTRACT.
  # System framework headers are skipped; ErrorList.h is
  # generated just below. Fails loudly naming the includer if a
  # header is nowhere in the tree.
  python3 - "$REYNARD_DIR" "$EXTRACT" "$GECKO_DIST/include" <<'PY'
import os, re, shutil, sys
roots, inc = sys.argv[1:-1], sys.argv[-1]
prefer = ("widget/uikit/", "toolkit/xre/", "mobile/ios/",
          "GeckoView.framework/Headers/", "widget/cocoa/")
index = {}
for root in roots:
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames
                       if d not in (".git", "node_modules")
                       and not d.startswith("obj-")]
        for fn in filenames:
            if fn.endswith(".h"):
                p = os.path.join(dirpath, fn)
                rel = os.path.relpath(p, root)
                rank = next((i for i, s in enumerate(prefer) if s in rel),
                            len(prefer))
                cur = index.get(fn)
                if cur is None or (rank, len(rel)) < cur[0]:
                    index[fn] = ((rank, len(rel)), p)
seen, queue = set(), []
for dirpath, _, filenames in os.walk(inc):
    for fn in filenames:
        if fn.endswith(".h"):
            queue.append(os.path.join(dirpath, fn))
while queue:
    path = queue.pop()
    if path in seen:
        continue
    seen.add(path)
    text = open(path, errors="ignore").read()
    for delim, name in re.findall(
            r'#\s*(?:import|include)\s*(<|")([^>"]+)[>"]', text):
        if delim == "<" and not name.startswith(("GeckoView/", "mozilla/")):
            continue  # system framework / libc header
        if "/" in name and not name.startswith(("GeckoView/", "mozilla/")):
            continue
        dest = (os.path.join(inc, name) if "/" in name
                else os.path.join(os.path.dirname(path), name))
        if os.path.exists(dest):
            queue.append(dest)
            continue
        if os.path.basename(name) == "ErrorList.h":
            continue  # generated below from ErrorList.py
        hit = index.get(os.path.basename(name))
        if not hit:
            sys.exit("missing header %s included by %s: "
                     "not found under %s" % (name, path, roots))
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        shutil.copyfile(hit[1], dest)
        print("staged header %s <- %s" % (name, hit[1]))
        queue.append(dest)
print("header closure ok:", len(seen), "headers")
PY
  test -f "$GECKO_DIST/include/GeckoView/GeckoViewRuntimeSupport.h"
  python3 - "$FF/xpcom/base/ErrorList.py" \
          "$GECKO_DIST/include/ErrorList.h" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
ns = {}
exec(compile(open(src).read(), src, "exec"), ns)
errors, modules = ns["errors"], ns["modules"]
with open(dst, "w") as f:
    f.write("/* Generated by build-spike.sh from xpcom/base/ErrorList.py\n"
            "   (upstream ErrorList.h is a configure product). */\n"
            "#ifndef ErrorList_h_\n#define ErrorList_h_\n"
            "#include <stdint.h>\n")
    f.write("#define NS_ERROR_MODULE_BASE_OFFSET 0x%x\n"
            % ns["MODULE_BASE_OFFSET"])
    for name, mod in modules.items():
        f.write("#define NS_ERROR_MODULE_%s %d\n" % (name, mod.num))
    f.write("enum nsresult : uint32_t {\n")
    for name, value in errors.items():
        f.write("  %s = 0x%08x,\n" % (name, value & 0xffffffff))
    f.write("};\n#endif\n")
print("ErrorList.h: %d errors, %d modules" % (len(errors), len(modules)))
PY
  test -f "$GECKO_DIST/include/mozilla/Likely.h"
  test -f "$GECKO_DIST/include/ErrorList.h"
  grep -q NS_ERROR_PHISHING_URI "$GECKO_DIST/include/ErrorList.h"
  # mozilla-config.h is generated by configure; only MOZILLA_VERSION
  # is used (GeckoRuntimeBridge). Derive it from engine/release.txt.
  MOZ_VER="$(sed -E 's/^FIREFOX_([0-9]+)_([0-9]+)_([0-9]+)_RELEASE.*/\1.\2.\3/' \
             "$REYNARD_DIR/engine/release.txt")"
  printf '#define MOZILLA_VERSION "%s"\n' "$MOZ_VER" \
    > "$GECKO_DIST/include/mozilla-config.h"
  log "assembled dist, MOZILLA_VERSION=$MOZ_VER"
fi
test -f "$GECKO_DIST/bin/XUL"
test -d "$GECKO_DIST/include/GeckoView"
log "Gecko dist: $GECKO_DIST"
ls "$GECKO_DIST/bin" | head -40

# Plugin Package.swift expects Sources/gecko-dist -> dist
PLUG_IOS="$APP_DIR/src-tauri/plugins/account-session/ios"
ln -sfn "$GECKO_DIST" "$PLUG_IOS/Sources/gecko-dist"

# ---------- stage 2: 叠号本体 ----------
export IPHONEOS_DEPLOYMENT_TARGET="16.0"
cd "$APP_DIR"
npm ci
# Official iOS CI installs xcodegen + libimobiledevice + cocoapods;
# the earlier spike-less CI only had xcodegen and failed exit 101
# during the Rust/Tauri iOS build. Match upstream exactly.
for pkg in xcodegen libimobiledevice cocoapods ldid; do
  brew list "$pkg" >/dev/null 2>&1 || brew install "$pkg"
done

if [ ! -f src-tauri/gen/apple/project.yml ]; then
  npm run tauri -- ios init --ci --skip-targets-install
fi
# Run #6 failed compiling a stray SpikeApp.swift (references a
# nonexistent GeckoRuntimeDelegate; not in this repo/zip and not
# referenced by the plugin entry). Remove any copy injected into
# the generated project or plugin sources, logging it first.
find "$APP_DIR/src-tauri" -name 'SpikeApp.swift' -print | while read -r f; do
  log "removing stray SpikeApp.swift: $f"
  sed -n '1,40p' "$f" || true
  rm -f "$f"
done
log "generated Tauri iOS project shape:"
find src-tauri/gen/apple -maxdepth 3 -type f | sort | head -80
for f in $(find src-tauri/gen/apple -name 'main.swift' -o -name 'Info.plist' | head -10); do
  echo "--- $f"; sed -n '1,60p' "$f" || true
done

# Runs #8/#9 died cloning Brendonovich/swift-rs (SwiftPM dep of
# the Tauri Swift package): "expected flush after ref listing",
# pre-warm retries included. swift-rs 1.0.9 (revision
# 207e4bfe5d36fdd0cc08f28d1849ff94ac7e24b8, matching
# Package.resolved) is vendored under vendor/ (source tree in
# vendor/swift-rs, plus vendor/swift-rs.bundle preserving the
# exact commit/tag so SPM's revision pin still validates).
# Redirect every git fetch of the upstream URL to a local bare
# repo cloned from the bundle via insteadOf in the global git
# config: this covers SPM, Xcode's package resolution in the
# generated Tauri project, and swift-rs's own build script,
# none of which need network for this dependency anymore.
export GIT_TERMINAL_PROMPT=0
for repo in "$ROOT/.." "$REYNARD_DIR"; do
  git -C "$repo" config --local \
    --unset-all 'http.https://github.com/.extraheader' 2>/dev/null || true
done
VENDOR_SWIFT_RS="$ROOT/vendor/swift-rs"
test -f "$VENDOR_SWIFT_RS/Package.swift"
test -f "$ROOT/vendor/swift-rs.bundle"
SWIFT_RS_BARE="$OUT_DIR/swift-rs.git"
rm -rf "$SWIFT_RS_BARE"
git clone --bare --quiet "$ROOT/vendor/swift-rs.bundle" "$SWIFT_RS_BARE"
git -C "$SWIFT_RS_BARE" update-ref refs/heads/main \
  207e4bfe5d36fdd0cc08f28d1849ff94ac7e24b8
git -C "$SWIFT_RS_BARE" symbolic-ref HEAD refs/heads/main
git config --global --unset-all "url.$SWIFT_RS_BARE.insteadOf" 2>/dev/null || true
for url in "https://github.com/Brendonovich/swift-rs" \
           "https://github.com/Brendonovich/swift-rs.git"; do
  git config --global --add "url.$SWIFT_RS_BARE.insteadOf" "$url"
done
# Verify the redirect resolves locally to the pinned revision
# (no network involved). Do NOT `swift package resolve` here:
# run #10 died on it because the plugin Package.swift depends
# on ../.tauri/tauri-api, which only exists after the
# tauri-plugin build script runs during the本体 build below
# (ios init does not generate it). The本体 build resolves SPM
# itself and will fetch swift-rs through the insteadOf
# redirect above, so no pre-warm is needed.
test "$(git ls-remote https://github.com/Brendonovich/swift-rs \
        refs/tags/1.0.9 | cut -f1)" \
     = "207e4bfe5d36fdd0cc08f28d1849ff94ac7e24b8"
log "swift-rs vendored redirect ok: $SWIFT_RS_BARE"

# Main-process ownership merge (2026-12-21, run #11 crash fix):
# replace the generated Tauri main.mm so Gecko initializes first
# (Reynard order) and Tauri's start_app performs the one real
# UIApplicationMain via the XUL GOT hook. See GeckoMainHook.h.
# Fallback to the stock entry if the hook cannot install; the
# account page then refuses to open instead of crashing.
MAIN_MM="$(find src-tauri/gen/apple/Sources -name 'main.mm' -print -quit)"
test -n "$MAIN_MM" && test -f "$MAIN_MM"
log "overwriting generated main.mm: $MAIN_MM"
cat "$MAIN_MM"
cat > "$MAIN_MM" <<'EOF'
#include "bindings/bindings.h"

extern "C" int spike_install_gecko_main_hook(void (*startApp)(void));
extern "C" int spike_gecko_main(int argc, char **argv);
extern "C" void spike_diag_log_c(const char *stage);

int main(int argc, char *argv[]) {
  spike_diag_log_c("main enter");
  if (spike_install_gecko_main_hook(&ffi::start_app)) {
    return spike_gecko_main(argc, argv);
  }
  spike_diag_log_c("main hook install failed, stock tauri entry");
  ffi::start_app();
  return 0;
}
EOF
grep -q spike_gecko_main "$MAIN_MM"

# Build Rust lib + Xcode app via the existing script, but stop
# before its zip step by capturing the .app it produces.
bash scripts/build-ios-ipa.sh 2>&1 | tee "$OUT_DIR/build-ios.log"
APP_PATH="$(find src-tauri/target/ios/Build -maxdepth 1 -name '*.app' -print -quit)"
test -n "$APP_PATH" && test -d "$APP_PATH"
log "built app: $APP_PATH"

# ---------- stage 3: merge engine ----------
WORK="$OUT_DIR/Payload"
rm -rf "$WORK"; mkdir -p "$WORK"
cp -R "$APP_PATH" "$WORK/Muse.app"
APP="$WORK/Muse.app"
mkdir -p "$APP/Frameworks" "$APP/PlugIns"

# Engine binaries + resources. Reynard ships these under
# Frameworks/ (dylibs + XUL) and Frameworks/GeckoView.framework/
# Frameworks/ (chrome/resources). Mirror both so resource lookup
# succeeds whichever relative path the engine uses.
cp -R "$GECKO_DIST/bin/." "$APP/Frameworks/"
mkdir -p "$APP/Frameworks/GeckoView.framework/Frameworks"
cp -R "$GECKO_DIST/bin/." "$APP/Frameworks/GeckoView.framework/Frameworks/"
# Swift-layer framework binary for the Helper process (extracted
# from the known-good museAPP tipa by CI before this script runs
# into $ROOT/engine-extract/, see workflow).
if [ -d "$ROOT/engine-extract/GeckoView.framework" ]; then
  cp -R "$ROOT/engine-extract/GeckoView.framework/GeckoView" \
        "$APP/Frameworks/GeckoView.framework/GeckoView"
  cp -R "$ROOT/engine-extract/GeckoView.framework/Info.plist" \
        "$APP/Frameworks/GeckoView.framework/Info.plist" || true
fi
if [ -d "$ROOT/engine-extract/Reynard Helper.appex" ]; then
  cp -R "$ROOT/engine-extract/Reynard Helper.appex" "$APP/PlugIns/"
  plutil -replace CFBundleIdentifier -string "com.ldjx.accountmanager.Helper" \
    "$APP/PlugIns/Reynard Helper.appex/Info.plist"
fi

# ts_ptrace_jit helper (TrollStore JIT attach)
CLANG_PATH="$(xcrun --sdk iphoneos --find clang)"
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
"$CLANG_PATH" -arch arm64 -isysroot "$SDK_PATH" -miphoneos-version-min=13.0 -Os \
  "$ROOT/gecko/JIT/Unsandboxed/ptrace_jit.c" -o "$APP/ts_ptrace_jit"
chmod 0755 "$APP/ts_ptrace_jit"

# ---------- stage 4: fake-sign + package ----------
# Entitlements: Reynard private set with our bundle id.
python3 - "$ROOT/gecko/Entitlements/Reynard.private.entitlements" \
          "$OUT_DIR/app.entitlements" "com.ldjx.accountmanager" <<'PY'
import plistlib, sys
src, dst, bid = sys.argv[1], sys.argv[2], sys.argv[3]
d = plistlib.load(open(src, 'rb'))
d['application-identifier'] = bid
plistlib.dump(d, open(dst, 'wb'))
PY
python3 - "$ROOT/gecko/Helper/Entitlements/Reynard-Helper.private.entitlements" \
          "$OUT_DIR/helper.entitlements" "com.ldjx.accountmanager.Helper" <<'PY'
import plistlib, sys
src, dst, bid = sys.argv[1], sys.argv[2], sys.argv[3]
d = plistlib.load(open(src, 'rb'))
d['application-identifier'] = bid
plistlib.dump(d, open(dst, 'wb'))
PY

EXE="$(plutil -extract CFBundleExecutable raw "$APP/Info.plist")"

# Crash fix (2026-12-20, run #9): do not rely on
# LD_RUNPATH_SEARCH_PATHS / linker flags reaching the final
# binary (the "@executable_path" prefix was reported swallowed
# in earlier packages, leaving literal "path/Frameworks").
# Rewrite LC_RPATH directly with install_name_tool AFTER
# packaging and BEFORE ldid re-signing (install_name_tool
# invalidates the existing signature). Idempotent: delete the
# known-bad literal entries (tolerating absence), add each
# required entry only if missing (adding a duplicate errors).
# Single quotes keep "@executable_path" unexpanded by the shell.
fix_rpaths() {
  local bin="$1"; shift
  local bad want cur
  for bad in 'path/Frameworks' '/Frameworks' \
             'path/Frameworks/GeckoView.framework' 'ft'; do
    install_name_tool -delete_rpath "$bad" "$bin" 2>/dev/null || true
  done
  cur="$(otool -l "$bin" | awk '/LC_RPATH/{f=1} f&&/path /{print $2; f=0}')"
  for want in "$@"; do
    if ! printf '%s\n' "$cur" | grep -Fxq "$want"; then
      log "install_name_tool -add_rpath $want $bin"
      install_name_tool -add_rpath "$want" "$bin"
    fi
  done
}
fix_rpaths "$APP/$EXE" '@executable_path/Frameworks'
if [ -f "$APP/PlugIns/Reynard Helper.appex/Reynard Helper" ]; then
  fix_rpaths "$APP/PlugIns/Reynard Helper.appex/Reynard Helper" \
    '@executable_path/../../Frameworks' \
    '@executable_path/../../Frameworks/GeckoView.framework'
fi

ldid -S"$ROOT/gecko/JIT/Unsandboxed/ptrace_jit.entitlements" "$APP/ts_ptrace_jit"
if [ -d "$APP/PlugIns/Reynard Helper.appex" ]; then
  ldid -S"$OUT_DIR/helper.entitlements" "$APP/PlugIns/Reynard Helper.appex/Reynard Helper"
fi
for lib in "$APP"/Frameworks/*.dylib "$APP/Frameworks/XUL" \
           "$APP/Frameworks/GeckoView.framework/GeckoView"; do
  [ -f "$lib" ] && ldid -S "$lib" || true
done
ldid -S"$OUT_DIR/app.entitlements" "$APP/$EXE"
rm -rf "$APP/_CodeSignature"

# Crash-fix verification (2026-12-20): main executable must carry
# a real LC_RPATH "@executable_path/Frameworks" so dyld resolves
# @rpath/XUL etc. Parse otool load commands (not strings: the
# substring "path/Frameworks" also occurs inside the correct
# "@executable_path/Frameworks"). Fail the build loudly if the
# runpath is missing or is the bare literal "path/Frameworks".
log "main executable LC_RPATH entries:"
otool -l "$APP/$EXE" | awk '/LC_RPATH/{f=1} f&&/path /{print; f=0}'
HELPER_EXE="$APP/PlugIns/Reynard Helper.appex/Reynard Helper"
python3 - "$APP/$EXE" "$HELPER_EXE" <<'PYEOF'
import os, struct, sys
BAD = {'path/Frameworks', '/Frameworks',
       'path/Frameworks/GeckoView.framework', 'ft'}
def rpaths_of(path):
    data = open(path, 'rb').read()
    assert data[:4] == bytes.fromhex('cffaedfe'), \
        'not little-endian Mach-O 64: ' + path
    ncmds = struct.unpack_from('<I', data, 16)[0]
    off, rpaths = 32, []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd == 0x8000001c:  # LC_RPATH
            po = struct.unpack_from('<I', data, off + 8)[0]
            rpaths.append(
                data[off+po:off+cmdsize].split(b'\0')[0].decode())
        off += cmdsize
    return rpaths
main = rpaths_of(sys.argv[1])
print('main LC_RPATH =', main)
assert '@executable_path/Frameworks' in main, \
    'missing @executable_path/Frameworks rpath'
assert not (BAD & set(main)), \
    'bad literal rpath present: %s' % (BAD & set(main))
if os.path.isfile(sys.argv[2]):
    helper = rpaths_of(sys.argv[2])
    print('helper LC_RPATH =', helper)
    assert '@executable_path/../../Frameworks' in helper, \
        'helper missing @executable_path/../../Frameworks rpath'
    assert not (BAD & set(helper)), \
        'helper bad literal rpath present: %s' % (BAD & set(helper))
print('LC_RPATH check passed')
PYEOF

(cd "$OUT_DIR" && zip -qry "Muse-gecko-spike.tipa" Payload -x "._*" -x ".DS_Store")
ls -lh "$OUT_DIR/Muse-gecko-spike.tipa"
shasum -a 256 "$OUT_DIR/Muse-gecko-spike.tipa"

python3 - "$OUT_DIR/Muse-gecko-spike.tipa" <<'PY'
import plistlib, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
names = z.namelist()
info = plistlib.loads(z.read('Payload/Muse.app/Info.plist'))
print({k: info.get(k) for k in
       ('CFBundleDisplayName','CFBundleIdentifier','MinimumOSVersion')})
assert info.get('CFBundleIdentifier') == 'com.ldjx.accountmanager'
for need in ('Payload/Muse.app/Frameworks/XUL',
             'Payload/Muse.app/ts_ptrace_jit',
             'Payload/Muse.app/PlugIns/Reynard Helper.appex/Info.plist'):
    assert need in names, f'missing {need}'
exe = 'Payload/Muse.app/' + info['CFBundleExecutable']
data = z.read(exe)
assert b'sync.ai2026.loc.cc' in data
for marker in (b'gecko-main-hook', b'runtime-ready', b'bind-session',
               b'autofill-attach', b'load-uri', b'jit-status',
               b'load-fallback', b'present-no-animation',
               b'all-delegates-bound', b'load-watchdog',
               b'dispatcher-force-activate', b'heartbeat-main',
               b'button-back-tapped', b'mainthread-fix',
               b'child-process-sync', b'jit-watchdog',
               b'runloop-pump', b'cookie-sync-captured',
               b'cookie-sync enter', b'keyboard-avoidance',
               b'zh-locale-applied', b'download-handler',
               b'file-upload-picker', b'cookie-sync-v2',
               b'gecko-profile-forced', b'photo-library-picker',
               b'back-button-leftmost', b'per-account-proxy-prefs',
               b'permission-prompt-dialog',
               b'new-session-load-same-tab', b'identity-claim-v2',
               b'back-button-leftmost-v2', b'photo-library-picker always-offered',
               b'staging helper-container', b'partition-keys',
               b'download-handler load-request', b'identity-claim-v3',
               b'upload-files-path-array', b'proxy-system-coexist',
               b'back-async-capture'):
    assert marker in data, f'missing hook marker {marker}'
assert b'ldjx7.dpdns.org' not in data
print('spike package checks passed')
PY
log "done: $OUT_DIR/Muse-gecko-spike.tipa"
