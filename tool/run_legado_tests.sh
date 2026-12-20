#!/usr/bin/env bash
#
# 跑 Legado 相关用例（默认 4 片，避免单次跑太久）。
#
# 用法：
#   tool/run_legado_tests.sh                 # QuickJS（缺原生库就先编）
#   LEGADO_JS_ENGINE=interpreter tool/run_legado_tests.sh   # 纯 Dart 解释器
#   SHARD=19 tool/run_legado_tests.sh        # 自定义每片文件数
set -euo pipefail

cd "$(dirname "$0")/.."

# flutter 不在 PATH 时，用 FLUTTER_BIN 指定（本机路径请自行 export，不要写进仓库）
if [ -n "${FLUTTER_BIN:-}" ]; then
  export PATH="$FLUTTER_BIN:$PATH"
fi

LIB="$PWD/.fixtures/quickjs/libflutter_qjs_next_plugin.so"
if [ ! -f "$LIB" ]; then
  echo "== 编译 QuickJS 原生库 =="
  ./tool/build_quickjs_native.sh >/dev/null
fi
export FLUTTER_QJS_NEXT_LIBRARY="$LIB"

ENGINE="${LEGADO_JS_ENGINE:-quickjs}"
export LEGADO_JS_ENGINE="$ENGINE"
SHARD="${SHARD:-19}"

rm -rf /tmp/legado_files
files=($(ls test/legado_*.dart))
echo "引擎: $ENGINE　文件: ${#files[@]}　每片: $SHARD"

fail=0
for ((i = 0; i * SHARD < ${#files[@]}; i++)); do
  batch=("${files[@]:$((i * SHARD)):SHARD}")
  echo "== 第 $((i + 1)) 片（${#batch[@]} 个文件）=="
  flutter test "${batch[@]}" || fail=1
done
exit $fail