#!/bin/bash
# Phase 0: 交叉编译 libtorrent 2.0.16 为 iOS arm64 静态库
# 产物：.ci-cache/bt/libtorrent.a（可被 actions/cache 缓存）
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BT="$ROOT/.ci-cache/bt"
mkdir -p "$BT"
cd "$BT"

if [ -f "$BT/libtorrent.a" ]; then
  echo "libtorrent.a exists, skip build"
  ls -lh "$BT/libtorrent.a"
  exit 0
fi

# 1) Boost headers
if [ ! -d "$BT/boost_1_87_0" ]; then
  if [ ! -f "$BT/boost.tar.bz2" ]; then
    curl -sL -o "$BT/boost.tar.bz2" https://archives.boost.io/release/1.87.0/source/boost_1_87_0.tar.bz2
  fi
  tar xjf "$BT/boost.tar.bz2" -C "$BT" boost_1_87_0/boost
fi

# 2) libtorrent 2.0.16
if [ ! -d "$BT/libtorrent-2.0.16" ]; then
  if [ ! -f "$BT/lt.tar.gz" ]; then
    curl -sL -o "$BT/lt.tar.gz" https://github.com/arvidn/libtorrent/archive/refs/tags/v2.0.16.tar.gz
  fi
  tar xzf "$BT/lt.tar.gz" -C "$BT"
fi

# 3) try_signal 子模块
if [ ! -d "$BT/try_signal" ]; then
  git clone --depth 1 https://github.com/arvidn/try_signal.git "$BT/try_signal"
fi

# 4) 补丁：Xcode Clang 对 Boost.Variant 的 void ?: 推导更严格
#   仅把「返回类型为 void」的包装函数改为显式 -> void 的 lambda；
#   非 void 函数（read_some / write_some / local_endpoint / available 等）必须保留 return！
python3 - <<'PY'
import re, pathlib
p = pathlib.Path("libtorrent-2.0.16/include/libtorrent/aux_/polymorphic_socket.hpp")
src = p.read_text()
if "TORRENT_FWD_CALL_VOID" not in src:
    old_macro = "#define TORRENT_FWD_CALL(x) \\\n\treturn boost::apply_visitor([&](auto& s){ return s.x; }, *this)"
    new_macro = old_macro + "\n\n#define TORRENT_FWD_CALL_VOID(x) \\\n\tboost::apply_visitor([&](auto& s) -> void { s.x; }, *this)"
    src = src.replace(old_macro, new_macro)

    void_funcs = ["open", "close", "bind", "async_read_some", "async_write_some",
                  "async_connect", "io_control", "set_option", "non_blocking", "get_option"]

    lines = src.splitlines()
    out = []
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        is_void_sig = any(re.match(r"void\s+" + fn + r"\s*\(", stripped) for fn in void_funcs)
        if is_void_sig:
            depth = 0
            started = False
            while i < len(lines):
                l = lines[i]
                if "TORRENT_FWD_CALL(" in l:
                    l = l.replace("TORRENT_FWD_CALL(", "TORRENT_FWD_CALL_VOID(")
                out.append(l)
                depth += l.count("{") - l.count("}")
                if "{" in l:
                    started = True
                i += 1
                if started and depth == 0:
                    break
            continue
        out.append(line)
        i += 1

    src = "\n".join(out) + "\n"
    p.write_text(src)
    print("patched polymorphic_socket.hpp (void functions only)")
else:
    print("already patched")
PY
grep -n "TORRENT_FWD_CALL_VOID" libtorrent-2.0.16/include/libtorrent/aux_/polymorphic_socket.hpp | head -25

# 5) 编译
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
TS_INC="$(dirname "$(find "$BT/try_signal" -name 'try_signal.hpp' | head -1)")"
export CXXFLAGS="-arch arm64 -miphoneos-version-min=13.0 -std=c++17 -O2 -DNDEBUG -fPIC -gline-tables-only -isysroot $SDK -I $BT/libtorrent-2.0.16/include -I $BT/libtorrent-2.0.16/src -I $BT/boost_1_87_0 -I $BT/try_signal/include -I $TS_INC -DTORRENT_DISABLE_LOGGING=1 -DTORRENT_USE_ASSERTS=0 -DTORRENT_USE_INVARIANT_CHECKS=0 -Wno-deprecated-declarations"
export BT_DIR="$BT"

compile_one() {
  f="$1"
  case "$f" in
    */src/kademlia/*) base="kademlia_$(basename "$f" .cpp)" ;;
    */src/ed25519/*)  base="ed25519_$(basename "$f" .cpp)" ;;
    *)                base="$(basename "$f" .cpp)" ;;
  esac
  xcrun --sdk iphoneos clang++ $CXXFLAGS -c "$f" -o "$BT_DIR/obj/$base.o" 2> "$BT_DIR/obj/$base.err" || echo "FAILED: $f"
}
export -f compile_one

mkdir -p "$BT/obj" "$BT/out"
FILES="$BT/libtorrent-2.0.16/src/*.cpp $BT/libtorrent-2.0.16/src/kademlia/*.cpp $BT/libtorrent-2.0.16/src/ed25519/*.cpp $BT/try_signal/try_signal.cpp $BT/try_signal/signal_error_code.cpp"
ls $FILES | xargs -P 6 -I{} bash -c 'compile_one "{}"'
FAILED=$(grep -l "error:" "$BT/obj"/*.err 2>/dev/null | wc -l | tr -d ' ')
echo "failed files: $FAILED"
if [ "$FAILED" != "0" ]; then
  grep -h "error:" "$BT/obj"/*.err | sed 's/^.*error: //' | sort | uniq -c | sort -rn | head -20
  exit 1
fi
ar rcs "$BT/libtorrent.a" "$BT/obj"/*.o
ls -lh "$BT/libtorrent.a"
echo "BT build OK"
