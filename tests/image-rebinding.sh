#!/bin/sh
set -eu
root="$1/images"
mkdir -p "$root/Early.framework" "$root/Late.framework"
cc="xcrun --sdk macosx clang++ -std=c++17"
$cc -O2 -fobjc-arc -Isrc -dynamiclib src/SymbolHook.mm tests/image-observer.cpp \
    -framework AudioToolbox -install_name @rpath/Observer.dylib -o "$root/Observer.dylib"
for framework in Early Late; do
    fixups="-Wl,-fixup_chains"
    if [ "$framework" = Early ]; then fixups="-Wl,-no_fixup_chains"; fi
    $cc -O2 -dynamiclib "$fixups" -DPROBE=${framework}Call tests/image-probe.cpp -framework AudioToolbox \
        -install_name "@rpath/$framework.framework/$framework" -o "$root/$framework.framework/$framework"
done
$cc -O2 tests/image-main.cpp -framework AudioToolbox "$root/Observer.dylib" "$root/Early.framework/Early" \
    -Wl,-rpath,@executable_path -o "$root/image-test"
(cd "$root" && ./image-test)
