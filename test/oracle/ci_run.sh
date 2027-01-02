#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# =====================================================================
# 무료 Oracle XE 컨테이너로 1회차 / 2회차(SCALE=1) 를 끝까지 돌리고 자동 채점
#   ACCEPT_ORACLE_LICENSE=yes bash test/oracle/ci_run.sh <대상> [회차...]        (x86_64 + docker)
#   대상  11g        Oracle XE 11.2.0.2, AL32UTF8
#         11g-ko16   위와 같고 DB 문자셋만 KO16MSWIN949 (빈 DB 를 만든 직후 바꿈. 테스트 전용 방법)
#         21c-ko16   Oracle 공식 XE 21.3 이미지, KO16MSWIN949 로 DB 생성 (오래 걸림)
#   회차  1 2 (기본 둘 다)
#   전제  PGHOST/PGPORT/PGUSER(superuser) 로 접속되는 빈 PostgreSQL, PG_CONFIG, sudo
#   결과  $OUT (기본 ./ora_ci_out) 에 로그 / 리포트 / 정답지. 예상 밖의 차이가 있으면 종료 코드 1
#   Oracle XE 이미지와 Instant Client 는 Oracle 라이선스 대상 -> 읽고 동의한 사람이 ACCEPT_ORACLE_LICENSE=yes 로 실행
# =====================================================================
set -uo pipefail
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="${1:-}"; [ $# -gt 0 ] && shift
ROUNDS=("$@"); [ ${#ROUNDS[@]} -gt 0 ] || ROUNDS=(1 2)
OUT="${OUT:-$PWD/ora_ci_out}"
C=pgmover_ora
die() { echo "[중단] $*" >&2; exit 1; }
sec() { echo; echo "######## $*"; }

[ "${ACCEPT_ORACLE_LICENSE:-}" = yes ] || die "Oracle 라이선스에 동의해야 실행할 수 있음 (ACCEPT_ORACLE_LICENSE=yes)
  Instant Client: https://www.oracle.com/downloads/licenses/instant-client-lic.html
  Oracle XE     : 컨테이너 이미지 안내 페이지의 라이선스 조건 (11g: github.com/gvenzl/oci-oracle-xe, 21c: container-registry.oracle.com)"
case "$T" in
  11g|11g-ko16) IMG=docker.io/gvenzl/oracle-xe:11-full; SVC=XE; PDB=""; CLIENT=19 ;;
  21c-ko16)     IMG=container-registry.oracle.com/database/express:21.3.0-xe; SVC=XEPDB1; PDB=XEPDB1; CLIENT=23 ;;
  *) die "대상: 11g | 11g-ko16 | 21c-ko16" ;;
esac
case "$T" in *-ko16) WANT_CS=KO16MSWIN949 ;; *) WANT_CS=AL32UTF8 ;; esac
for r in "${ROUNDS[@]}"; do [[ "$r" =~ ^[12]$ ]] || die "회차는 1 또는 2"; done
[ "$(uname -m)" = x86_64 ] || die "Oracle XE 는 x86_64 전용"
: "${PG_CONFIG:?PG_CONFIG 필요}"
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
PW="Ci_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
P=(psql -X -q -v ON_ERROR_STOP=1)
FAIL=0
result() { echo "$1 | $2 | $3" | tee -a "$OUT/result.txt"; [ "$1" != FAIL ] || FAIL=1; }   # PASS/FAIL/INFO | 항목 | 내용

# ---------------------------------------------------------------- 오라클
sysdba() { { [ -z "$PDB" ] || echo "ALTER SESSION SET CONTAINER = $PDB;"; cat; } | docker exec -i $C sqlplus -S -L / as sysdba; }
wait_ready() {
  local i
  for ((i = 0; i < $1; i++)); do
    [[ "$(docker logs $C 2>&1)" == *'DATABASE IS READY TO USE'* ]] && return 0
    [ "$(docker inspect -f '{{.State.Running}}' $C 2>/dev/null)" = true ] || { docker logs $C 2>&1 | tail -30; die "오라클 컨테이너가 멈춤"; }
    [ $((i % 12)) -ne 0 ] || echo "  DB 준비 대기 $((i * 5 / 60))분"
    sleep 5
  done
  docker logs $C 2>&1 | tail -40; die "오라클이 시간 안에 안 뜸"
}
sec "오라클 시작: $T ($IMG)"
if [ "$T" = 21c-ko16 ]; then
  # 이미지에 들어 있는 DB(AL32UTF8) 대신 빈 폴더를 붙여 새로 만들게 함
  mkdir -p "$OUT/../oradata" && sudo chown 54321:54321 "$OUT/../oradata"
  docker run -d --name $C -p 1521:1521 --shm-size=2g -e ORACLE_PWD="$PW" -e ORACLE_CHARACTERSET=$WANT_CS \
    -v "$(cd "$OUT/.." && pwd)/oradata:/opt/oracle/oradata" $IMG >/dev/null || die "컨테이너 시작 실패"
  wait_ready 540
else
  docker run -d --name $C -p 1521:1521 --shm-size=2g -e ORACLE_PASSWORD="$PW" $IMG >/dev/null || die "컨테이너 시작 실패"
  wait_ready 180
fi
if [ "$T" = 11g-ko16 ]; then
  sec "DB 문자셋 변경 (사용자 데이터가 없는 새 DB 에서만 가능한 방법)"
  docker exec -i $C sqlplus -S -L / as sysdba <<SQL
SHUTDOWN IMMEDIATE
STARTUP MOUNT
ALTER SYSTEM ENABLE RESTRICTED SESSION;
ALTER SYSTEM SET JOB_QUEUE_PROCESSES = 0 SCOPE = MEMORY;
ALTER DATABASE OPEN;
ALTER DATABASE CHARACTER SET INTERNAL_USE $WANT_CS;
SHUTDOWN IMMEDIATE
STARTUP
ALTER SYSTEM REGISTER;
SQL
  sleep 10
fi
CS=$(printf 'SET HEADING OFF FEEDBACK OFF PAGESIZE 0\nSELECT value FROM nls_database_parameters WHERE parameter = %s;\n' "'NLS_CHARACTERSET'" | sysdba | tr -d '[:space:]')
CS=${CS#Sessionaltered.}
VER=$(printf 'SET HEADING OFF FEEDBACK OFF PAGESIZE 0\nSELECT version FROM v$instance;\n' | sysdba | grep -oE '[0-9]+(\.[0-9]+){3,}' | head -1)
echo "버전 $VER / 문자셋 $CS"
[ "$CS" = "$WANT_CS" ] || die "문자셋이 $WANT_CS 가 아님: $CS"
result INFO "소스" "Oracle $VER, $CS"
echo 'GRANT EXECUTE ON SYS.DBMS_CRYPTO TO SYSTEM WITH GRANT OPTION;' | sysdba    # 채점기의 해시 함수용

docker exec $C rm -rf /tmp/pgmover_oracle
docker cp "$BASE/test/oracle" $C:/tmp/pgmover_oracle >/dev/null || die "테스트 파일 복사 실패"
round() {   # 오라클 서버(컨테이너) 안에서 round.sh 실행
  docker exec -i -e ORA_PW="$PW" -e ORA_CONN="//localhost:1521/$SVC" -e YES=1 -e KEEP_FREE_GB=2 -e WORK=/tmp/pgmover_round \
    $C bash /tmp/pgmover_oracle/round.sh "$@"
}

# ---------------------------------------------------------------- oracle_fdw
sec "oracle_fdw + Instant Client $CLIENT"
rm -rf "$OUT/../pgmover_fdw"
bash "$BASE/fdw/download.sh" --client $CLIENT --out "$OUT/../pgmover_fdw" --accept-oracle-license || die "Instant Client 받기 실패"
sudo bash "$OUT/../pgmover_fdw/build.sh" --pg-config "$PG_CONFIG" || die "oracle_fdw 빌드 실패"

# ---------------------------------------------------------------- 이관 + 채점
M="$BASE/pgmover.sh"
make_conf() {   # $1=견본 $2=DB [추가 줄...]
  local tpl=$1 db=$2; shift 2
  { grep -vE '^(PGHOST|PGPORT|PGUSER|PGDATABASE|SRC_DBSERVER)=' "$BASE/conf/$tpl"
    printf 'PGHOST=%s\nPGPORT=%s\nPGUSER=%s\nPGDATABASE=%s\nSRC_DBSERVER=//localhost:1521/%s\n' "$PGHOST" "$PGPORT" "$PGUSER" "$db" "$SVC"
    printf '%s\n' "$@"; } >"$OUT/$db.conf"
  chmod 600 "$OUT/$db.conf"; export PGMOVER_CONF="$OUT/$db.conf"
  "${P[@]}" -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE template0 ENCODING 'UTF8'"
}
q() { "${P[@]}" -d "$DB" -At -c "$1"; }
step() { echo "--- pgmover $*"; "$M" "$@"; }
expect0() { local n; n=$(q "$2") || n="조회 실패"; if [ "$n" = 0 ]; then result PASS "$1" "0"; else result FAIL "$1" "$n"; [ -z "${3:-}" ] || q "$3"; fi; }

grade() {   # grade <이름> <PG스키마> <오라클스키마> <무시할 것 SQL 조건>
  local bad="FROM bench_fp.compare('$2', '$3') WHERE status NOT IN ('OK', 'NEAR', 'ROUNDED') AND NOT ($4)"
  "${P[@]}" -d "$DB" -c "SELECT * FROM bench_fp.summary('$2', '$3')" | tee -a "$OUT/$DB.score.txt"
  expect0 "$1: 채점 불일치 ($2)" "SELECT count(*) $bad" "SELECT tab, col, metric, ora, pg, status, note $bad LIMIT 60"
}
load_fp() {
  "${P[@]}" -d "$DB" -f "$BASE/bench/fingerprint_pg.sql"
  docker cp $C:/tmp/pgmover_round/bench_fp_oracle.csv "$OUT/$DB.fp.csv" >/dev/null || die "정답지 복사 실패"
  "${P[@]}" -d "$DB" -c "TRUNCATE bench_fp.ora" -c "\\copy bench_fp.ora FROM '$OUT/$DB.fp.csv' CSV HEADER" || die "정답지 읽기 실패"
}

round1() {
  DB=ci_round1
  sec "1회차 (변환 기능) 적재"; round load 1 || die "1회차 적재 실패"
  sec "1회차 이관"
  make_conf pgmover.conf.oracle-test $DB
  step install && step analyze && step schema || die "1회차 install/analyze/schema 실패"
  # 0x00 이 든 NULL_CHAR 만 실패하는 게 정상 -> ORA_STRIP_ZEROS=on 으로 재시도
  step data
  expect0 "1회차: NULL_CHAR 외에 실패한 청크" "SELECT count(*) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE k.status <> 'done' AND t.src_table <> 'NULL_CHAR'" \
    "SELECT t.src_table, left(k.error, 300) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE k.status <> 'done'"
  echo 'ORA_STRIP_ZEROS=on' >>"$PGMOVER_CONF"
  step data || result FAIL "1회차: data 재실행" "실패"
  step index; step verify || result FAIL "1회차: verify" "불일치"
  step fk; step view; step viewcheck
  step report "$OUT/$DB.report.txt" >/dev/null
  "${P[@]}" -d $DB -v charset="$CS" -A -F ' | ' -f "$BASE/test/oracle/check_result.sql" >"$OUT/$DB.check.txt"
  grep -E '\| (FAIL|SKIP)$' "$OUT/$DB.check.txt"
  result INFO "1회차: 객체/값 확인" "PASS $(grep -c '| PASS$' "$OUT/$DB.check.txt") / FAIL $(grep -c '| FAIL$' "$OUT/$DB.check.txt") / SKIP $(grep -c '| SKIP$' "$OUT/$DB.check.txt")"
  if grep -q '| PASS$' "$OUT/$DB.check.txt" && ! grep -q '| FAIL$' "$OUT/$DB.check.txt"; then result PASS "1회차: check_result" "FAIL 없음"; else result FAIL "1회차: check_result" "위 FAIL 확인"; fi
  expect0 "1회차: 뷰 결과 다름 (V_DUAL 은 SYSDATE 라 제외)" "SELECT count(*) FROM pgmover.views WHERE v_status IN ('mismatch', 'error') AND tgt_view <> 'v_dual'" \
    "SELECT tgt_view, v_status, left(v_note, 300) FROM pgmover.views WHERE v_status IN ('mismatch', 'error')"
  load_fp
  # 일부러 뺀 테이블과 0x00 을 지운 컬럼은 다른 게 정상
  grade "1회차" app PGMIG_SRC "(status = 'MISSING_TAB' AND tab IN ('cust_addr', 'rowid_ref', 'emp_dup', 'colcase', 'tmp_backup_emp', 'mv_dept_sal')) OR (tab = 'null_char' AND col = 'txt')"
  grade "1회차" ref PGMIG_REF false
}

# NVARCHAR2 / NCHAR 는 해시 합계 대신 실제 바이트로도 비교 (채점기 자체의 변환 실수를 구분하기 위함)
#   오라클에 저장된 원본(AL16UTF16) 을 그대로 꺼내 PG 의 값을 UTF-16 으로 바꾼 것과 비교. BENCH_TEXT 의 경계값 행(ID < 100)
nchar_truth() {
  { [ -z "$PDB" ] || echo "ALTER SESSION SET CONTAINER = $PDB;"
    cat <<'SQL'
SET HEADING OFF FEEDBACK OFF PAGESIZE 0 LINESIZE 1000 TRIMSPOOL ON
SELECT 'ROW,' || ID || ',nvc,' || RAWTOHEX(UTL_RAW.CAST_TO_RAW(NVC)) || ',' || RAWTOHEX(UTL_RAW.CONVERT(UTL_RAW.CAST_TO_RAW(NVC), 'AMERICAN_AMERICA.AL32UTF8', 'AMERICAN_AMERICA.AL16UTF16')) FROM PGMIG_BENCH.BENCH_TEXT WHERE ID < 100 AND NVC IS NOT NULL ORDER BY ID;
SELECT 'ROW,' || ID || ',nch,' || RAWTOHEX(UTL_RAW.CAST_TO_RAW(RTRIM(NCH))) || ',' || RAWTOHEX(UTL_RAW.CONVERT(UTL_RAW.CAST_TO_RAW(RTRIM(NCH)), 'AMERICAN_AMERICA.AL32UTF8', 'AMERICAN_AMERICA.AL16UTF16')) FROM PGMIG_BENCH.BENCH_TEXT WHERE ID < 100 AND RTRIM(NCH) IS NOT NULL ORDER BY ID;
SQL
  } | docker exec -i $C sqlplus -S -L / as sysdba | sed -n 's/^ROW,//p' | tr -d '\r ' >"$OUT/nchar_truth.csv"
}
nchar_rows() {   # 현재 $DB 의 값과 비교. utf16 = 저장된 원본, conv = 채점기가 쓰는 변환
  "${P[@]}" -d "$DB" <<SQL
CREATE TEMP TABLE o (id int, col text, utf16 text, conv text);
\\copy o FROM '$OUT/nchar_truth.csv' CSV
-- 코드포인트 -> UTF-16BE 16진수
CREATE FUNCTION pg_temp.u16(s text) RETURNS text LANGUAGE sql AS \$\$
  SELECT string_agg(CASE WHEN c < 65536 THEN lpad(upper(to_hex(c)), 4, '0')
                         ELSE upper(to_hex(55296 + ((c - 65536) >> 10))) || upper(to_hex(56320 + ((c - 65536) & 1023))) END, '' ORDER BY i)
    FROM (SELECT ascii(x) c, i FROM unnest(string_to_array(s, NULL)) WITH ORDINALITY u(x, i)) t \$\$;
CREATE TEMP VIEW j AS
  SELECT o.*, v.val, pg_temp.u16(v.val) = o.utf16 AS pg_ok, upper(encode(convert_to(v.val, 'UTF8'), 'hex')) = o.conv AS same_as_conv
    FROM o JOIN pgmig_bench.bench_text b USING (id)
    CROSS JOIN LATERAL (SELECT CASE o.col WHEN 'nvc' THEN b.nvc ELSE rtrim(b.nch::text) END AS val) v;
SELECT id, col, pg_ok AS "PG = 저장된 원본", same_as_conv AS "PG = 채점기 변환", val AS "PG 값", left(utf16, 48) AS "원본 UTF-16", left(conv, 48) AS "채점기 변환"
  FROM j WHERE NOT pg_ok OR pg_ok IS NULL OR NOT same_as_conv ORDER BY col, id;
SELECT 'nchar 행: ' || count(*) || ', 원본과 같음: ' || count(*) FILTER (WHERE pg_ok) FROM j;
CREATE TABLE IF NOT EXISTS bench_fp.nchar_rows AS SELECT id, col, pg_ok, same_as_conv FROM j;
SQL
}

round2() {
  DB=ci_round2
  sec "2회차 (정확도, SCALE=1) 적재"; round load 2 1 || die "2회차 적재 실패"
  sec "2회차 이관"
  make_conf pgmover.conf.bench $DB
  step install && step analyze && step schema || die "2회차 install/analyze/schema 실패"
  step data || result FAIL "2회차: data" "실패한 청크 있음"
  step index; step verify || result FAIL "2회차: verify" "불일치"
  step fk; step view; step viewcheck
  step report "$OUT/$DB.report.txt" >/dev/null
  expect0 "2회차: 실패한 DDL" "SELECT count(*) FROM pgmover.ddl WHERE status = 'failed'" "SELECT object, left(error, 300) FROM pgmover.ddl WHERE status = 'failed'"
  expect0 "2회차: 생성 실패한 뷰 (PL/SQL 함수를 쓰는 V_B_FUNC 제외)" "SELECT count(*) FROM pgmover.views WHERE status = 'failed' AND tgt_view <> 'v_b_func'" \
    "SELECT tgt_view, left(error, 300) FROM pgmover.views WHERE status = 'failed'"
  expect0 "2회차: 뷰 결과 다름" "SELECT count(*) FROM pgmover.views WHERE v_status IN ('mismatch', 'error')" \
    "SELECT tgt_view, v_status, left(v_note, 300) FROM pgmover.views WHERE v_status IN ('mismatch', 'error')"
  load_fp
  # TIMESTAMP(9) 가 마이크로초로 반올림되며 자정을 넘는 행 (19c 에서도 같은 결과)
  grade "2회차" pgmig_bench PGMIG_BENCH "tab = 'bench_time' AND col = 't9'"
  nchar_truth; sec "NVARCHAR2 / NCHAR 행 단위 비교 (ORA_NCHAR=auto)"; nchar_rows
  expect0 "2회차: NVARCHAR2/NCHAR 가 저장된 원본과 다른 행" "SELECT CASE WHEN count(*) = 0 THEN -1 ELSE count(*) FILTER (WHERE pg_ok IS NOT TRUE) END FROM bench_fp.nchar_rows"
  expect0 "2회차: 채점기 변환이 원본과 다른 행" "SELECT count(*) FILTER (WHERE same_as_conv IS NOT TRUE AND pg_ok) FROM bench_fp.nchar_rows"
  [ "$CS" != AL32UTF8 ] || return 0

  sec "참고: ORA_NCHAR=off 로 옮기면 NVARCHAR2 / NCHAR 가 어떻게 되는지"
  local x list=""
  for x in BIG WIDE LOB PART NOPK CHARPK NUM TIME% ACCT PARENT CHILD IDENT; do list+="${list:+,}PGMIG_BENCH.BENCH_$x"; done
  DB=ci_nchar_off
  make_conf pgmover.conf.bench $DB "ORA_NCHAR=off" "EXCLUDE_TABLES='$list'" "SPLIT_COLS="
  step install && step analyze && step schema && step data && step verify
  load_fp; nchar_rows
  result INFO "ORA_NCHAR=off: 원본과 달라진 행 (NVARCHAR2/NCHAR)" "$(q "SELECT count(*) FILTER (WHERE pg_ok IS NOT TRUE) || ' / ' || count(*) FROM bench_fp.nchar_rows")"
  result INFO "ORA_NCHAR=off: verify 가 찾은 불일치 청크" "$(q "SELECT count(*) FROM pgmover.tasks WHERE v_status <> 'ok'")"
  result INFO "ORA_NCHAR=off: 채점기가 찾은 불일치" "$(q "SELECT coalesce(string_agg(col || ':' || metric, ' '), '없음') FROM bench_fp.compare('pgmig_bench', 'PGMIG_BENCH') WHERE tab = 'bench_text' AND status = 'DIFF'")"
}

# 회차마다 따로 실행 -> 1회차가 중간에 멈춰도 2회차 결과는 볼 수 있음
for r in "${ROUNDS[@]}"; do
  ( "round$r"; exit $FAIL ) || { FAIL=1; grep -q "^FAIL | ${r}회차" "$OUT/result.txt" || result FAIL "${r}회차" "중간에 멈춤 (로그의 [중단] 확인)"; }
done
sec "결과 ($T)"; cat "$OUT/result.txt"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  { echo "### $T"; echo; echo "| 판정 | 항목 | 내용 |"; echo "|---|---|---|"; sed 's/^/| /; s/$/ |/' "$OUT/result.txt"; } >>"$GITHUB_STEP_SUMMARY"
fi
exit $FAIL
