#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# =====================================================================
# 릴리스 tarball + sha256 생성 (naturalTuna/pgmon, pgplanwise 과 같은 방식)
#   bash scripts/make_release.sh             -> dist/pgmover-X.Y.Z.tar.gz, .sha256
#   bash scripts/make_release.sh --version   -> 버전만
#   bash scripts/make_release.sh --notes     -> CHANGELOG 의 해당 버전 내용만
#   버전은 pgmover.sh, 파일 시각은 CHANGELOG.txt 의 날짜를 씀
#     -> 같은 내용이면 언제 어디서 만들어도 sha256 이 같음 (pg_project 의 modules.lock 과 대조하는 값)
#   커밋된 파일만 담음 (접속 정보가 든 conf/pgmover.conf, 리포트는 안 들어감)
# =====================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "[make_release] $*" >&2; exit 1; }

VER=$(sed -nE 's/^VERSION=([0-9.]+)$/\1/p' pgmover.sh)
[[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "pgmover.sh 의 VERSION 이 X.Y.Z 형식이 아님: $VER"
MVER=$(python3 -c 'import json; print(json.load(open("manifest.json"))["version"])')
[[ "$MVER" == "$VER" ]] || die "manifest.json version($MVER) 이 pgmover.sh($VER) 과 다름"
[ "${1:-}" != --version ] || { echo "$VER"; exit 0; }
DATE=$(sed -nE "s/^v${VER//./\\.} \(([0-9]{4}-[0-9]{2}-[0-9]{2})\)\$/\1/p" CHANGELOG.txt)
[ -n "$DATE" ] || die "CHANGELOG.txt 에 'v$VER (YYYY-MM-DD)' 항목이 없음"
if [ "${1:-}" = --notes ]; then
  awk -v h="v$VER (" 'index($0,h)==1{on=1;next} /^v[0-9]/{on=0} on && !/^-+$/' CHANGELOG.txt | sed -E 's/^\[(.*)\]$/### \1/; s/^  - /- /'
  exit 0
fi
[ -z "$(git status --porcelain)" ] || die "커밋하지 않은 변경이 있음 -> 커밋 후 다시 실행"

NAME="pgmover-$VER"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/$NAME" dist
git archive HEAD -- . ':(exclude).github' ':(exclude).gitignore' ':(exclude)scripts' | tar -xf - -C "$W/$NAME"
find "$W/$NAME" \( -type d -o -name '*.sh' \) -exec chmod 755 {} +
find "$W/$NAME" -type f ! -name '*.sh' -exec chmod 644 {} +
LC_ALL=C tar --sort=name --format=ustar --mtime="$DATE 00:00:00Z" --owner=0 --group=0 --numeric-owner \
  -C "$W" -cf - "$NAME" | gzip -n -9 >"dist/$NAME.tar.gz"
( cd dist && sha256sum "$NAME.tar.gz" >"$NAME.tar.gz.sha256" && cat "$NAME.tar.gz.sha256" )
