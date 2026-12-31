#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmig
# =====================================================================
# [인터넷 되는 서버] oracle_fdw 소스 + Oracle Instant Client 를 받아 폴더 하나로 묶음
#   만들어진 폴더를 통째로 폐쇄망 PG 서버에 옮기고 build.sh 실행
# =====================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${PGMIG_FDW_VERSIONS:-$HERE/versions.conf}"

usage() {
  cat <<EOF
사용법: bash $(basename "$0") [--client 23|19] [--out 폴더] [--accept-oracle-license]
  --client 23   소스가 Oracle 19c 이상 (기본)
  --client 19   소스가 Oracle 11.2 ~ 18c
  --out 폴더    저장할 곳 (기본 ./pgmig_fdw)
  --accept-oracle-license   라이선스 동의 질문 생략 (읽고 동의한 경우에만)
EOF
}
die() { echo "ERROR: $*" >&2; exit 1; }

CLIENT=23 OUT=./pgmig_fdw ACCEPT=no
while [ $# -gt 0 ]; do
  case "$1" in
    --client) [ $# -ge 2 ] || die "--client 값 필요"; CLIENT=$2; shift 2 ;;
    --out)    [ $# -ge 2 ] || die "--out 값 필요"; OUT=$2; shift 2 ;;
    --accept-oracle-license) ACCEPT=yes; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done
case "$CLIENT" in 23|19) ;; *) die "--client 는 23 또는 19" ;; esac
command -v sha256sum >/dev/null || die "sha256sum 필요"
command -v curl >/dev/null || command -v wget >/dev/null || die "curl 또는 wget 필요"
[ ! -e "$OUT" ] || [ -z "$(ls -A "$OUT" 2>/dev/null)" ] || die "$OUT 이 비어 있지 않음 (다른 --out 을 쓰거나 비울 것)"

v() { local n="IC${CLIENT}_$1"; printf '%s' "${!n}"; }

if [ "$ACCEPT" != yes ]; then
  cat <<EOF
Oracle Instant Client $(v VER) 를 Oracle 사이트에서 받음. Oracle 라이선스에 동의해야 쓸 수 있음
  https://www.oracle.com/downloads/licenses/instant-client-lic.html
  (받은 zip 안의 BASIC_LICENSE 도 확인. 고객사 등 외부에 전달하려면 재배포 조건을 먼저 볼 것)
EOF
  [ -t 0 ] || die "동의 여부를 물을 수 없음 -> 읽고 동의하면 --accept-oracle-license"
  read -rp "동의하고 받을까요? [y/N]: " a
  [[ "$a" =~ ^[Yy]$ ]] || die "취소함"
fi

mkdir -p "$OUT/files"
OUT="$(cd "$OUT" && pwd)"
get() {  # $1=URL $2=sha256
  local f="$OUT/files/${1##*/}" got
  echo "받는 중: ${1##*/}"
  if command -v curl >/dev/null; then curl -fSL --retry 2 -o "$f" "$1" || die "다운로드 실패: $1"
  else wget -O "$f" "$1" || die "다운로드 실패: $1"; fi
  got=$(sha256sum "$f" | cut -d' ' -f1)
  [ "$got" = "$2" ] || { rm -f "$f"; die "sha256 불일치 (${1##*/}): 기대 $2 / 실제 $got"; }
  echo "  sha256 확인"
}
get "$FDW_URL" "$FDW_SHA"
get "$(v BASIC_URL)" "$(v BASIC_SHA)"
get "$(v SDK_URL)" "$(v SDK_SHA)"

cat >"$OUT/bundle.conf" <<EOF
FDW_VER=$FDW_VER
FDW_FILE=${FDW_URL##*/}
IC_VER=$(v VER)
IC_GLIBC=$(v GLIBC)
BASIC_FILE=$(u=$(v BASIC_URL); echo "${u##*/}")
SDK_FILE=$(u=$(v SDK_URL); echo "${u##*/}")
EOF
cp "$HERE/build.sh" "$HERE/remove.sh" "$OUT/"
( cd "$OUT" && sha256sum files/* bundle.conf build.sh remove.sh >SHA256SUMS )
cat <<EOF

완료: $OUT ($(du -sh "$OUT" | cut -f1))
다음: 이 폴더를 PG 서버로 옮긴 뒤   bash build.sh --pg-config <PG설치경로>/bin/pg_config
      PG 서버에 필요한 패키지: gcc make unzip libaio (PG 는 헤더와 pg_config 가 있는 설치여야 함)
EOF
