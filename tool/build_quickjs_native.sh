#!/usr/bin/env bash
#
# 给 `flutter test` 编一份 QuickJS 原生库。
#
# 背景：`flutter_qjs_next` 是 dart:ffi 绑定的 QuickJS。跑 App 时原生库由
# Flutter 的 CMake/CocoaPods 构建流程产出；但 `flutter test` 跑在 Dart VM 里，
# 插件不会被构建，包里的 `_openQuickJsLibrary()` 就会去找
# `build/linux/x64/debug/bundle/lib/libflutter_qjs_next_plugin.so`，
# 找不到就抛 “Unable to load … native library for Flutter tests”。
#
# 这个脚本直接从包内的 `cxx/`（QuickJS 源码 + ffi.cpp）编一份出来，
# 不依赖 GTK / flutter 头文件，然后在测试前把它指给
# `FLUTTER_QJS_NEXT_LIBRARY` 即可。
#
# 用法：
#   tool/build_quickjs_native.sh            # 编到 .fixtures/quickjs/
#   export FLUTTER_QJS_NEXT_LIBRARY="$PWD/.fixtures/quickjs/libflutter_qjs_next_plugin.so"
#   flutter test test/legado_*.dart
#
# macOS 上同理（产物是 .dylib）；iOS/Android 跑 App 不需要这个脚本。
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
OUT_DIR="${OUT_DIR:-$ROOT/.fixtures/quickjs}"
PKG_DIR="$(ls -d "${PUB_CACHE:-$HOME/.pub-cache}"/hosted/pub.dev/flutter_qjs_next-* 2>/dev/null | sort -V | tail -1)"

if [ -z "${PKG_DIR:-}" ]; then
  echo "找不到 flutter_qjs_next 包，先跑 flutter pub get" >&2
  exit 1
fi

echo "package: $PKG_DIR"
mkdir -p "$OUT_DIR"
BUILD_DIR="$OUT_DIR/build"

cat > "$OUT_DIR/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.10)
include("$PKG_DIR/cxx/quickjs.cmake")
target_compile_options(quickjs PRIVATE "-fPIC")
project(legado_quickjs LANGUAGES CXX)
add_library(flutter_qjs_next_plugin SHARED "$PKG_DIR/cxx/ffi.cpp")
target_compile_features(flutter_qjs_next_plugin PUBLIC cxx_std_17)
target_compile_definitions(flutter_qjs_next_plugin PRIVATE FLUTTER_PLUGIN_IMPL)
target_include_directories(flutter_qjs_next_plugin PRIVATE "$PKG_DIR/cxx")
target_link_libraries(flutter_qjs_next_plugin PRIVATE quickjs)
set_property(TARGET flutter_qjs_next_plugin APPEND_STRING PROPERTY LINK_FLAGS " -Wl,--exclude-libs,ALL")
EOF

cmake -S "$OUT_DIR" -B "$BUILD_DIR" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$BUILD_DIR" -j"$(nproc 2>/dev/null || sysctl -n hw.ncpu)" >/dev/null

cp "$BUILD_DIR"/libflutter_qjs_next_plugin.* "$OUT_DIR"/
echo "built: $OUT_DIR/libflutter_qjs_next_plugin.*"
echo
echo "export FLUTTER_QJS_NEXT_LIBRARY=\"$OUT_DIR/libflutter_qjs_next_plugin.$( [ \"$(uname)\" = Darwin ] && echo dylib || echo so )\""