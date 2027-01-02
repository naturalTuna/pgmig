#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# 오라클 SQL 변환 점검: 변환한 문장을 실제로 실행해서 "오라클이라면 나올 값" 과 비교 (오라클 없이)
#   전제: PGHOST/PGPORT/PGUSER 로 접속 가능한 PostgreSQL
set -euo pipefail
BASE="$(cd "$(dirname "$0")/../.." && pwd)"
DB=pgmover_convert
P=(psql -X -q -v ON_ERROR_STOP=1)
export PGOPTIONS="-c client_min_messages=warning"
"${P[@]}" -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB ${CONVERT_DBOPT:-}"
{ cat "$BASE/sql/core.sql" "$BASE/sql/src_oracle.sql"; } | "${P[@]}" -d $DB -1 -f - >/dev/null
"${P[@]}" -d $DB -f "$BASE/test/convert/cases.sql"
