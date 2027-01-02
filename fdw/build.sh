#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# =====================================================================
# [PG 서버] download.sh 가 만든 폴더 안에서 실행. oracle_fdw 빌드 + 설치
#   - Instant Client 는 PG 라이브러리 폴더 안(pgmover_instantclient)에 넣고, 그 경로를 oracle_fdw.so 에 기록
#     -> LD_LIBRARY_PATH / ldconfig 설정, PG 재시작 필요 없음
#   - 설치한 파일 목록을 남겨서 remove.sh 가 그대로 지움
#   - HA 구성이면 모든 노드에서 실행
# =====================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 화면 언어: 로케일이 UTF-8 이면 한국어, 아니면 영어. PGMOVER_LANG=ko|en 으로 지정
UI=${PGMOVER_LANG:-${PGMIG_LANG:-}}; l=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
case "$UI" in ko|en) ;; *) case "${l,,}" in *.utf-8*|*.utf8*) UI=ko ;; *) UI=en ;; esac ;; esac
t() { if [ "$UI" = ko ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
die() { echo "ERROR: $(t "$1" "$2")" >&2; exit 1; }
usage() { t "사용법: bash $(basename "$0") [--pg-config 경로/pg_config]   (기본: PATH 의 pg_config)" \
            "Usage: bash $(basename "$0") [--pg-config path/pg_config]   (default: pg_config in PATH)"; echo; }

PGC=pg_config
while [ $# -gt 0 ]; do
  case "$1" in
    --pg-config) [ $# -ge 2 ] || die "--pg-config 값 필요" "--pg-config needs a value"; PGC=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done

# ---- 확인 (여기까지는 아무것도 바꾸지 않음) ----
[ -f "$HERE/SHA256SUMS" ] && [ -f "$HERE/bundle.conf" ] || die "download.sh 가 만든 폴더 안에서 실행할 것 (SHA256SUMS 없음)" "run this inside the folder created by download.sh (SHA256SUMS not found)"
( cd "$HERE" && sha256sum --quiet -c SHA256SUMS ) || die "파일이 깨졌거나 바뀜 -> 다시 옮길 것" "files are damaged or changed -> copy the folder again"
# shellcheck source=/dev/null
source "$HERE/bundle.conf"
[ "$(uname -m)" = x86_64 ] || die "x86_64 전용 (현재 $(uname -m))" "x86_64 only (this is $(uname -m))"
miss=""
for c in gcc make unzip tar ldd; do command -v $c >/dev/null || miss="$miss $c"; done
[ -z "$miss" ] || die "필요한 명령 없음:$miss" "missing commands:$miss"
PGC=$(command -v "$PGC") || die "pg_config 를 찾지 못함 -> --pg-config <PG설치경로>/bin/pg_config" "pg_config not found -> --pg-config <PG path>/bin/pg_config"
glibc=$(getconf GNU_LIBC_VERSION | awk '{print $2}')
[ "$(printf '%s\n' "$IC_GLIBC" "$glibc" | sort -V | head -1)" = "$IC_GLIBC" ] \
  || die "Instant Client $IC_VER 는 glibc $IC_GLIBC 이상 필요 (현재 $glibc) -> download.sh --client 19" "Instant Client $IC_VER needs glibc $IC_GLIBC or later (this is $glibc) -> download.sh --client 19"
[ -f "$("$PGC" --pgxs)" ] || die "PGXS 없음: $("$PGC" --pgxs) (postgresql-devel 필요)" "PGXS not found: $("$PGC" --pgxs) (postgresql-devel is needed)"
[ -f "$("$PGC" --includedir-server)/postgres.h" ] || die "PG 서버 헤더 없음: $("$PGC" --includedir-server)" "PostgreSQL server headers not found: $("$PGC" --includedir-server)"

LIB=$("$PGC" --pkglibdir); EXT="$("$PGC" --sharedir)/extension"
IC="$LIB/pgmover_instantclient"
[ ! -e "$LIB/pgmig_instantclient" ] || die "pgmig 이름일 때 설치한 oracle_fdw 가 있음 -> 그대로 쓰면 됨 (다시 하려면 remove.sh 먼저)" "oracle_fdw installed under the old name (pgmig) exists -> use it as is (to reinstall, run remove.sh first)"
[ ! -e "$IC" ] || die "이미 설치됨: $IC (다시 하려면 remove.sh 먼저)" "already installed: $IC (to reinstall, run remove.sh first)"
[ ! -e "$LIB/oracle_fdw.so" ] && [ ! -e "$EXT/oracle_fdw.control" ] \
  || die "oracle_fdw 가 이미 있음 (이 스크립트가 설치한 게 아님) -> 그대로 쓰면 되고, 덮어쓰지 않음" "oracle_fdw already exists (not installed by this script) -> use it as is, it is not overwritten"
for d in "$LIB" "$EXT"; do [ -w "$d" ] || die "쓰기 권한 없음: $d (PG 설치 계정 또는 root 로 실행)" "no write permission: $d (run as the PostgreSQL owner or root)"; done

echo "PG        : $("$PGC" --version)  ($LIB)"
echo "oracle_fdw: $FDW_VER / Instant Client $IC_VER"

# ---- 빌드 (임시 폴더) ----
TMP=$(mktemp -d); DONE=no
rollback() {
  rm -rf "$TMP"
  [ "$DONE" = yes ] && return
  rm -rf "$IC"; rm -f "$LIB/oracle_fdw.so" "$EXT/oracle_fdw.control" "$EXT"/oracle_fdw--*.sql
}
trap rollback EXIT
umask 022
mkdir "$TMP/ic" "$TMP/src"
unzip -q -o "$HERE/files/$BASIC_FILE" -d "$TMP/ic"
unzip -q -o "$HERE/files/$SDK_FILE" -d "$TMP/ic"
OH=$(find "$TMP/ic" -mindepth 1 -maxdepth 1 -type d -name 'instantclient_*')
[ -d "$OH" ] || die "zip 안에 instantclient_* 폴더가 없음" "no instantclient_* folder in the zip"
[ -e "$OH/libclntsh.so" ] || ln -s "$(cd "$OH" && ls libclntsh.so.* | sort -V | tail -1)" "$OH/libclntsh.so"
tar -xzf "$HERE/files/$FDW_FILE" -C "$TMP/src" --strip-components=1

echo "$(t "빌드 중" "building")"
# RUNPATH 는 라이브러리의 라이브러리까지는 안 찾아줌 -> --disable-new-dtags 로 RPATH 사용
make -C "$TMP/src" PG_CONFIG="$PGC" ORACLE_HOME="$OH" rpath= PG_LDFLAGS="-Wl,--disable-new-dtags,-rpath,$IC" >"$TMP/make.log" 2>&1 \
  || { tail -30 "$TMP/make.log" >&2; die "빌드 실패 (위 로그)" "build failed (see the log above)"; }

# ---- 설치 ----
rm -rf "$OH/sdk"
cp -a "$OH" "$IC"
chmod -R a+rX "$IC"
install -m 755 "$TMP/src/oracle_fdw.so" "$LIB/"
install -m 644 "$TMP/src/oracle_fdw.control" "$TMP"/src/oracle_fdw--*.sql "$EXT/"
if [ "$(id -u)" = 0 ]; then chown -R --reference="$LIB" "$IC" "$LIB/oracle_fdw.so"; chown --reference="$EXT" "$EXT"/oracle_fdw*; fi

lost=$(env -u LD_LIBRARY_PATH ldd "$LIB/oracle_fdw.so" | grep "not found" || true)
if [ -n "$lost" ]; then
  echo "$lost" >&2
  die "라이브러리 없음 (libaio.so.1 -> libaio, libnsl.so.1 -> libnsl 패키지 설치 후 다시 실행). 설치한 파일은 되돌림" "missing libraries (install libaio for libaio.so.1, libnsl for libnsl.so.1, then run again). Installed files were removed"
fi
{ echo "$LIB/oracle_fdw.so"; ls "$EXT"/oracle_fdw.control "$EXT"/oracle_fdw--*.sql; } >"$IC/PGMOVER_FILES"
DONE=yes
t "설치 완료 (PG 재시작 필요 없음)
다음: pgmover.sh install   (DB 안에 확장을 만드는 건 pgmover 가 함)
제거: pgmover.sh cleanup 한 뒤   bash remove.sh --pg-config $PGC" \
  "Installed (no PostgreSQL restart needed)
Next: pgmover.sh install   (pgmover creates the extension in the database)
Remove: pgmover.sh cleanup, then   bash remove.sh --pg-config $PGC"
echo
