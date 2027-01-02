#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# fdw/ 스크립트 점검 (Oracle 파일 없이). 가짜 Instant Client 와 가짜 oracle_fdw 로 받기 -> 빌드 -> 로드 -> 제거
#   PG_CONFIG=<pg_config> bash test/fdw/run_fdw.sh     (PG 에 접속되면 실제로 LOAD 까지 확인. 실제 PG 폴더는 안 건드림)
set -uo pipefail
export PGMOVER_LANG=ko      # 화면 문구를 확인하므로 고정
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REAL=$(command -v "${PG_CONFIG:-pg_config}") || { echo "PG_CONFIG 필요"; exit 1; }
W=$(mktemp -d); chmod 755 "$W"; trap 'rm -rf "$W"' EXIT
pass=0 fail=0
ok()  { echo "  [PASS] $1"; pass=$((pass + 1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail + 1)); [ -z "${2:-}" ] || sed 's/^/     /' "$2" | tail -8; }
yes_() { local n=$1; shift; if "$@" >"$W/log" 2>&1 </dev/null; then ok "$n"; else bad "$n" "$W/log"; fi; }
no_()  { local n=$1 re=$2; shift 2; if "$@" >"$W/log" 2>&1 </dev/null; then bad "$n (성공하면 안 됨)" "$W/log"
         elif grep -q -- "$re" "$W/log"; then ok "$n"; else bad "$n (메시지 다름)" "$W/log"; fi; }

# ---- 가짜 재료: libclntsh -> libnnz 처럼 라이브러리가 라이브러리를 부르는 구조 ----
I="$W/mk/instantclient_99_1"; mkdir -p "$I/sdk/include" "$W/mk/of/oracle_fdw-X" "$W/dl"
echo 'int nnz(void) { return 42; }' >"$W/mk/n.c"; echo 'int nnz(void); int oci_fake(void) { return nnz(); }' >"$W/mk/c.c"
gcc -shared -fPIC -o "$I/libnnz.so" "$W/mk/n.c" -Wl,-soname,libnnz.so
gcc -shared -fPIC -o "$I/libclntsh.so.99.1" "$W/mk/c.c" -Wl,-soname,libclntsh.so.99.1 -L"$I" -lnnz
echo 'int oci_fake(void);' >"$I/sdk/include/oci.h"; echo license >"$I/BASIC_LICENSE"
( cd "$W/mk" && zip -qr "$W/dl/basic.zip" instantclient_99_1 -x '*/sdk/*' && zip -qr "$W/dl/sdk.zip" instantclient_99_1/sdk )
S="$W/mk/of/oracle_fdw-X"
cat >"$S/oracle_fdw.c" <<'C'
#include "postgres.h"
#include "fmgr.h"
#include "oci.h"
PG_MODULE_MAGIC;
void _PG_init(void);
void _PG_init(void) { elog(NOTICE, "fake oci %d", oci_fake()); }
C
echo "default_version = '1.2'" >"$S/oracle_fdw.control"; echo "SELECT 1;" >"$S/oracle_fdw--1.2.sql"
cat >"$S/Makefile" <<'M'
MODULE_big = oracle_fdw
OBJS = oracle_fdw.o
EXTENSION = oracle_fdw
DATA = oracle_fdw--1.2.sql
PG_CPPFLAGS = -I"$(ORACLE_HOME)/sdk/include"
SHLIB_LINK = -L"$(ORACLE_HOME)/" -lclntsh
override with_llvm := no
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
M
tar -czf "$W/dl/fdw.tgz" -C "$W/mk/of" oracle_fdw-X
sum() { sha256sum "$W/dl/$1" | cut -d' ' -f1; }
conf() { cat >"$W/v.conf" <<C
FDW_VER=X
FDW_URL=file://$W/dl/fdw.tgz
FDW_SHA=${1:-$(sum fdw.tgz)}
IC23_VER=99
IC23_GLIBC=${2:-2.14}
IC23_BASIC_URL=file://$W/dl/basic.zip
IC23_BASIC_SHA=$(sum basic.zip)
IC23_SDK_URL=file://$W/dl/sdk.zip
IC23_SDK_SHA=$(sum sdk.zip)
C
}
# 설치 위치만 임시 폴더로 바꾼 pg_config
P="$W/pg"; mkdir -p "$P/lib" "$P/share/extension" "$P/bin"
cat >"$P/pg_config" <<C
#!/bin/bash
case "\$1" in --pkglibdir) echo $P/lib ;; --sharedir) echo $P/share ;; --bindir) echo $P/bin ;; *) exec $REAL "\$@" ;; esac
C
chmod +x "$P/pg_config"
export PGMOVER_FDW_VERSIONS="$W/v.conf"
D="$BASE/fdw/download.sh"; A=--accept-oracle-license
snap() { ( cd "$P" && find . | sort | sha256sum ); }

echo "== download =="
conf
no_  "라이선스 동의 없이는 안 받음" "동의" bash "$D" --out "$W/b0"
yes_ "받기 + sha256 확인" bash "$D" --out "$W/b" $A
no_  "비어 있지 않은 폴더에는 안 받음" "비어 있지 않음" bash "$D" --out "$W/b" $A
conf 0000
no_  "sha256 이 다르면 중단" "sha256 불일치" bash "$D" --out "$W/b1" $A
[ ! -e "$W/b1/files/fdw.tgz" ] && ok "  틀린 파일은 지움" || bad "틀린 파일이 남음"
conf "" 99.0
bash "$D" --out "$W/b2" $A >/dev/null 2>&1

echo "== build =="
B0=$(snap)
no_  "glibc 가 낮으면 안내하고 중단" "glibc 99.0 이상" bash "$W/b2/build.sh" --pg-config "$P/pg_config"
cp -r "$W/b" "$W/b3"; echo x >>"$W/b3/files/sdk.zip"
no_  "옮기다 깨진 파일이면 중단" "깨졌거나" bash "$W/b3/build.sh" --pg-config "$P/pg_config"
no_  "download 폴더가 아니면 중단" "download.sh" bash "$BASE/fdw/build.sh" --pg-config "$P/pg_config"
touch "$P/lib/oracle_fdw.so"
no_  "손으로 설치한 oracle_fdw 는 안 덮어씀" "이미 있음" bash "$W/b/build.sh" --pg-config "$P/pg_config"
no_  "  remove 도 안 지움" "흔적이 없음" bash "$W/b/remove.sh" --pg-config "$P/pg_config" --force
rm "$P/lib/oracle_fdw.so"
[ "$(snap)" = "$B0" ] && ok "중단되면 PG 폴더 그대로" || bad "중단 후 파일이 남음"
yes_ "빌드 + 설치" env -u LD_LIBRARY_PATH bash "$W/b/build.sh" --pg-config "$P/pg_config"
no_  "두 번 설치 안 함" "이미 설치됨" bash "$W/b/build.sh" --pg-config "$P/pg_config"
[ ! -d "$P/lib/pgmover_instantclient/sdk" ] && ok "sdk 는 설치 안 함" || bad "sdk 가 설치됨"
if psql -XAtw -d postgres -c "SELECT 1" >/dev/null 2>&1; then
  chmod -R a+rX "$W"
  psql -XAtw -d postgres -c "LOAD '$P/lib/oracle_fdw.so'" >"$W/log" 2>&1
  grep -q "fake oci 42" "$W/log" && ok "실행 중인 PG 가 재시작 없이 로드 (라이브러리의 라이브러리까지)" || bad "PG 로드" "$W/log"
else echo "  [SKIP] PG 접속 안 됨 -> LOAD 확인 생략"; fi

echo "== remove =="
stub() { printf '#!/bin/bash\n%s\n' "$1" >"$P/bin/psql"; chmod +x "$P/bin/psql"; }
stub 'exit 2'
no_  "PG 접속이 안 되면 안 지움" "확인 못 함" bash "$W/b/remove.sh" --pg-config "$P/pg_config"
stub 'case "$*" in *pg_database*) printf "postgres\nappdb\n" ;; *) [ "$PGDATABASE" = appdb ] && echo 1 || echo 0 ;; esac'
no_  "쓰는 DB 가 있으면 --force 여도 안 지움" "appdb" bash "$W/b/remove.sh" --pg-config "$P/pg_config" --force
stub 'case "$*" in *pg_database*) printf "postgres\nappdb\n" ;; *) echo 0 ;; esac'
yes_ "제거" bash "$W/b/remove.sh" --pg-config "$P/pg_config"
yes_ "다시 설치" env -u LD_LIBRARY_PATH bash "$W/b/build.sh" --pg-config "$P/pg_config"
mv "$P/lib/pgmover_instantclient" "$P/lib/pgmig_instantclient"; mv "$P/lib/pgmig_instantclient/PGMOVER_FILES" "$P/lib/pgmig_instantclient/PGMIG_FILES"
no_  "옛 이름(pgmig)으로 설치한 게 있으면 안 덮어씀" "pgmig 이름일 때" bash "$W/b/build.sh" --pg-config "$P/pg_config"
yes_ "옛 이름으로 설치한 것도 제거" bash "$W/b/remove.sh" --pg-config "$P/pg_config"
rm -f "$P/bin/psql"
[ "$(snap)" = "$B0" ] && ok "설치 전과 똑같음" || bad "제거 후 파일이 남음"
sed -i 's/oci_fake()/no_such_fn(/' "$S/oracle_fdw.c"; tar -czf "$W/dl/fdw.tgz" -C "$W/mk/of" oracle_fdw-X; conf
bash "$D" --out "$W/b4" $A >/dev/null 2>&1
no_  "컴파일 실패" "빌드 실패" bash "$W/b4/build.sh" --pg-config "$P/pg_config"
[ "$(snap)" = "$B0" ] && ok "  실패해도 PG 폴더 그대로" || bad "빌드 실패 후 파일이 남음"
echo "결과: PASS $pass / FAIL $fail"
[ $fail -eq 0 ]
