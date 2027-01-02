#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# =====================================================================
# [PG 서버] build.sh 가 설치한 oracle_fdw / Instant Client 제거
#   DB 에 oracle_fdw 확장이 남아 있으면 지우지 않음 (pgmover.sh cleanup 먼저)
#   손으로 설치한 oracle_fdw 는 건드리지 않음
# =====================================================================
set -euo pipefail
# 화면 언어: 로케일이 UTF-8 이면 한국어, 아니면 영어. PGMOVER_LANG=ko|en 으로 지정
UI=${PGMOVER_LANG:-${PGMIG_LANG:-}}; l=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
case "$UI" in ko|en) ;; *) case "${l,,}" in *.utf-8*|*.utf8*) UI=ko ;; *) UI=en ;; esac ;; esac
t() { if [ "$UI" = ko ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
die() { echo "ERROR: $(t "$1" "$2")" >&2; exit 1; }
usage() { t "사용법: bash $(basename "$0") [--pg-config 경로/pg_config] [--force]   (접속 정보는 PGHOST/PGPORT/PGUSER)
  --force  DB 에 접속해서 사용 여부를 확인하지 못해도 지움" \
            "Usage: bash $(basename "$0") [--pg-config path/pg_config] [--force]   (connection: PGHOST/PGPORT/PGUSER)
  --force  remove even if usage in the databases cannot be checked"; echo; }

PGC=pg_config FORCE=no
while [ $# -gt 0 ]; do
  case "$1" in
    --pg-config) [ $# -ge 2 ] || die "--pg-config 값 필요" "--pg-config needs a value"; PGC=$2; shift 2 ;;
    --force) FORCE=yes; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done
PGC=$(command -v "$PGC") || die "pg_config 를 찾지 못함 -> --pg-config <PG설치경로>/bin/pg_config" "pg_config not found -> --pg-config <PG path>/bin/pg_config"
LIB=$("$PGC" --pkglibdir); EXT="$("$PGC" --sharedir)/extension"; IC="$LIB/pgmover_instantclient"
LIST="$IC/PGMOVER_FILES"
if [ ! -f "$LIST" ] && [ -f "$LIB/pgmig_instantclient/PGMIG_FILES" ]; then IC="$LIB/pgmig_instantclient"; LIST="$IC/PGMIG_FILES"; fi   # v1.2.0 까지의 이름
[ -f "$LIST" ] || die "build.sh 로 설치한 흔적이 없음 ($IC) -> 지울 것 없음" "not installed by build.sh ($IC) -> nothing to remove"
[ -w "$LIB" ] && [ -w "$EXT" ] || die "쓰기 권한 없음 (PG 설치 계정 또는 root 로 실행)" "no write permission (run as the PostgreSQL owner or root)"

PSQL="$("$PGC" --bindir)/psql"
if dbs=$("$PSQL" -XAtw -d postgres -c "SELECT datname FROM pg_database WHERE datallowconn" 2>/dev/null); then
  used="" unknown=""
  while IFS= read -r d; do
    r=$(PGDATABASE="$d" "$PSQL" -XAtw -c "SELECT count(*) FROM pg_extension WHERE extname = 'oracle_fdw'" 2>/dev/null </dev/null) || { unknown="$unknown $d"; continue; }
    [ "$r" = 0 ] || used="$used $d"
  done <<<"$dbs"
  [ -z "$used" ] || die "oracle_fdw 를 쓰는 DB 가 있음:$used -> pgmover.sh cleanup (또는 DROP EXTENSION oracle_fdw) 먼저" "databases still use oracle_fdw:$used -> run pgmover.sh cleanup (or DROP EXTENSION oracle_fdw) first"
  [ -z "$unknown" ] || [ "$FORCE" = yes ] || die "확인 못 한 DB:$unknown (직접 확인했으면 --force)" "databases not checked:$unknown (use --force if you checked them yourself)"
elif [ "$FORCE" != yes ]; then
  die "PG 에 접속하지 못해 사용 중인지 확인 못 함 -> 접속 정보를 주거나, 직접 확인했으면 --force" "cannot connect to PostgreSQL to check usage -> set the connection, or use --force if you checked it yourself"
fi

while IFS= read -r f; do
  case "$f" in "$LIB"/oracle_fdw.so|"$EXT"/oracle_fdw*) rm -f "$f" ;; *) echo "$(t "건너뜀 (예상 밖 경로): $f" "skipped (unexpected path): $f")" >&2 ;; esac
done <"$LIST"
rm -rf "$IC"
echo "$(t "제거 완료: oracle_fdw, Instant Client" "removed: oracle_fdw, Instant Client")"
