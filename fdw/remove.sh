#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmig
# =====================================================================
# [PG 서버] build.sh 가 설치한 oracle_fdw / Instant Client 제거
#   DB 에 oracle_fdw 확장이 남아 있으면 지우지 않음 (pgmig.sh cleanup 먼저)
#   손으로 설치한 oracle_fdw 는 건드리지 않음
# =====================================================================
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
usage() { echo "사용법: bash $(basename "$0") [--pg-config 경로/pg_config] [--force]   (접속 정보는 PGHOST/PGPORT/PGUSER)
  --force  DB 에 접속해서 사용 여부를 확인하지 못해도 지움"; }

PGC=pg_config FORCE=no
while [ $# -gt 0 ]; do
  case "$1" in
    --pg-config) [ $# -ge 2 ] || die "--pg-config 값 필요"; PGC=$2; shift 2 ;;
    --force) FORCE=yes; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done
PGC=$(command -v "$PGC") || die "pg_config 를 찾지 못함 -> --pg-config <PG설치경로>/bin/pg_config"
LIB=$("$PGC" --pkglibdir); EXT="$("$PGC" --sharedir)/extension"; IC="$LIB/pgmig_instantclient"
[ -f "$IC/PGMIG_FILES" ] || die "build.sh 로 설치한 흔적이 없음 ($IC) -> 지울 것 없음"
[ -w "$LIB" ] && [ -w "$EXT" ] || die "쓰기 권한 없음 (PG 설치 계정 또는 root 로 실행)"

PSQL="$("$PGC" --bindir)/psql"
if dbs=$("$PSQL" -XAtw -d postgres -c "SELECT datname FROM pg_database WHERE datallowconn" 2>/dev/null); then
  used="" unknown=""
  while IFS= read -r d; do
    r=$(PGDATABASE="$d" "$PSQL" -XAtw -c "SELECT count(*) FROM pg_extension WHERE extname = 'oracle_fdw'" 2>/dev/null </dev/null) || { unknown="$unknown $d"; continue; }
    [ "$r" = 0 ] || used="$used $d"
  done <<<"$dbs"
  [ -z "$used" ] || die "oracle_fdw 를 쓰는 DB 가 있음:$used -> pgmig.sh cleanup (또는 DROP EXTENSION oracle_fdw) 먼저"
  [ -z "$unknown" ] || [ "$FORCE" = yes ] || die "확인 못 한 DB:$unknown (직접 확인했으면 --force)"
elif [ "$FORCE" != yes ]; then
  die "PG 에 접속하지 못해 사용 중인지 확인 못 함 -> 접속 정보를 주거나, 직접 확인했으면 --force"
fi

while IFS= read -r f; do
  case "$f" in "$LIB"/oracle_fdw.so|"$EXT"/oracle_fdw*) rm -f "$f" ;; *) echo "건너뜀 (예상 밖 경로): $f" >&2 ;; esac
done <"$IC/PGMIG_FILES"
rm -rf "$IC"
echo "제거 완료: oracle_fdw, Instant Client"
