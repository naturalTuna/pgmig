#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmig
# 문서가 프로그램과 맞는지: 버전, 명령, 설정 이름, 오류 번호 (DB 필요 없음)
set -euo pipefail
cd "$(dirname "$0")/.."
bad=0
need() { grep -qF -- "$2" "$1" || { echo "  [FAIL] $1 에 없음: $2"; bad=1; }; }

V=$(sed -n 's/^VERSION=//p' pgmig.sh)
need README.txt "pgmig v$V"; need docs/ai-guide.md "pgmig $V"
for c in $(PGMIG_LANG=en ./pgmig.sh --help | sed -nE 's/^  ([a-z]+) .*  .*/\1/p' | sort -u); do need docs/ai-guide.md "\`$c"; done
for o in $(PGMIG_LANG=en ./pgmig.sh --help | grep -oE -- '--[a-z-]+' | sort -u); do need docs/ai-guide.md "$o"; done
for k in $(grep -oE '^#?[A-Z][A-Z_]+=' conf/pgmig.conf.example | tr -d '#=' | sort -u); do
  case "$k" in SRC_PG_*) ;; *) need docs/ai-guide.md "\`$k\`" ;; esac
done
codes=$(grep -ohE '\b(die|err|warn) [0-9]{4} |fail\([0-9]{4}|PGMIG-9[0-9]{3}' pgmig.sh sql/*.sql | grep -oE '[0-9]{4}' | sort -u)
for n in $codes; do need docs/guide.txt "PGMIG-$n"; need docs/ai-guide.md "$n"; done
# 문서에만 있고 프로그램에는 없는 번호
for n in $(grep -ohE 'PGMIG-[0-9]{4}' docs/* README.txt | grep -oE '[0-9]{4}' | sort -u); do
  grep -qx "$n" <<<"$codes" || { echo "  [FAIL] 프로그램에 없는 번호: $n"; bad=1; }
done
[ $bad = 0 ] && echo "문서 확인: 명령, 설정, 오류 번호 $(wc -w <<<"$codes")개 전부 일치"
exit $bad
