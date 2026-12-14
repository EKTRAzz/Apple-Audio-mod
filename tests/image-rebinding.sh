#!/bin/sh
set -eu
root="$1/images"
mkdir -p "$root/Early.framework" "$root/Late.framework" "$root/LateTwo.framework"
cc="xcrun --sdk macosx clang++ -std=c++17"
$cc -O2 -Wall -Wextra -Werror -fobjc-arc -Isrc -dynamiclib src/SymbolHook.mm tests/image-observer.cpp \
    -framework AudioToolbox -install_name @rpath/Observer.dylib -o "$root/Observer.dylib"
for framework in Early Late LateTwo; do
    fixups="-Wl,-fixup_chains"
    if [ "$framework" = Early ]; then fixups="-Wl,-no_fixup_chains"; fi
    $cc -O2 -Wall -Wextra -Werror -dynamiclib "$fixups" -DPROBE=${framework}Call tests/image-probe.cpp -framework AudioToolbox \
        -install_name "@rpath/$framework.framework/$framework" -o "$root/$framework.framework/$framework"
done
$cc -O2 -Wall -Wextra -Werror tests/image-main.cpp -framework AudioToolbox "$root/Observer.dylib" "$root/Early.framework/Early" \
    -Wl,-rpath,@executable_path -o "$root/image-test"
(
    cd "$root"
    set +e
    ./image-test
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "=== image-test failed with exit $rc ===" >&2
        sleep 2
        python3 - <<'PY' >&2 || true
import glob, json, os
paths = sorted(
    glob.glob(os.path.expanduser("~/Library/Logs/DiagnosticReports/*image-test*")) +
    glob.glob(os.path.expanduser("~/Library/Logs/DiagnosticReports/Retired/*image-test*")) +
    glob.glob("/Library/Logs/DiagnosticReports/*image-test*")
)
print("Crash reports found:", paths)
for p in paths[-2:]:
    txt = open(p, errors="replace").read()
    lines = txt.splitlines()
    try:
        data = json.loads("\n".join(lines[1:]) if len(lines) > 1 and lines[1].lstrip().startswith("{") else txt)
        print("Exception:", data.get("exception"))
        print("Termination:", data.get("termination"))
        ft = data.get("faultingThread", 0)
        imgs = data.get("usedImages", [])
        threads = data.get("threads", [])
        if ft < len(threads):
            for fr in threads[ft].get("frames", [])[:20]:
                idx = fr.get("imageIndex", -1)
                iname = imgs[idx].get("name") if 0 <= idx < len(imgs) else "?"
                print(f"  {iname} + {fr.get('imageOffset')} {fr.get('symbol','')}")
    except Exception as e:
        print("Raw report head:", e, "\n", "\n".join(lines[:100]))
PY
        echo "=== otool -l image-test (segments/sections) ===" >&2
        otool -l ./image-test | grep -E "segname|sectname|initprot|maxprot|flags" >&2 || true
        exit $rc
    fi
)
