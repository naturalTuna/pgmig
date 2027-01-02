#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# pgmover selftest : 오라클 없이 postgres_fdw 로 코어 흐름(이관/검증/불일치 탐지/재이관/삭제)을 점검
#   전제: 실행 중인 PostgreSQL(superuser 접속, postgres_fdw 설치됨). PGHOST/PGPORT/PGUSER 환경변수 사용
#   DB 두 개(pgmover_st_src, pgmover_st_tgt)를 만들었다가 끝나면 지움
set -euo pipefail
BASE="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d)
P=(psql -X -q -v ON_ERROR_STOP=1)
pass=0; fail=0
ok()  { echo "  [PASS] $1"; pass=$((pass + 1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1: 기대=$3 실제=$2"; fi; }
tq() { "${P[@]}" -d pgmover_st_tgt -At -c "$1"; }

"${P[@]}" -d postgres -c "DROP DATABASE IF EXISTS pgmover_st_src" -c "DROP DATABASE IF EXISTS pgmover_st_tgt" \
                      -c "CREATE DATABASE pgmover_st_src" -c "CREATE DATABASE pgmover_st_tgt ${SELFTEST_DBOPT:-}"

"${P[@]}" -d pgmover_st_src <<'SQL'
CREATE SCHEMA app;
CREATE TABLE app.customers (id int PRIMARY KEY, name varchar(30) NOT NULL);
INSERT INTO app.customers SELECT g, 'cust' || g FROM generate_series(1, 500) g;
CREATE TABLE app.orders (id bigint PRIMARY KEY, cust int, amount numeric(12,2), memo varchar(50),
                         created timestamp, payload bytea, note text, ratio double precision);
INSERT INTO app.orders
SELECT g * 3, 1 + g % 500, (g * 7919 % 1000000) / 100.0,
       CASE WHEN g % 7 = 0 THEN NULL ELSE '메모 ' || g END,
       timestamp '2020-01-01' + g * interval '37 seconds',
       CASE WHEN g % 5 = 0 THEN NULL ELSE decode(md5(g::text), 'hex') END,
       CASE WHEN g % 11 = 0 THEN '' ELSE repeat('x', g % 40) END, g / 7.0
  FROM generate_series(1, 100000) g;
CREATE TABLE app.nopk (a int, b text);
INSERT INTO app.nopk SELECT g % 100, 'dup' FROM generate_series(1, 5000) g;
CREATE TABLE app."MixedCase" (id int PRIMARY KEY, "Val" text);
INSERT INTO app."MixedCase" SELECT g, 'v' || g FROM generate_series(1, 300) g;
CREATE TABLE app.codes (code char(3) PRIMARY KEY, name varchar(20));
INSERT INTO app.codes SELECT lpad(g::text, 3, '0'), 'name' || g FROM generate_series(1, 200) g;
CREATE TABLE app.pairs (a int, b int, v numeric, PRIMARY KEY (a, b));
INSERT INTO app.pairs SELECT g % 50, g, g * 1.5 FROM generate_series(1, 2000) g;
CREATE TABLE app.empty_t (id int PRIMARY KEY, t text);
CREATE TABLE app.arr (id int PRIMARY KEY, tags int[]);
INSERT INTO app.arr VALUES (1, '{1,2}');
-- PK 값이 한쪽으로 몰린 테이블: 1..29000 + 1조 근처 1000개 (균등 분할이면 한 청크에 29000행이 몰림)
CREATE TABLE app.skew (id bigint PRIMARY KEY, v text);
INSERT INTO app.skew SELECT g, 's' || g FROM generate_series(1, 29000) g;
INSERT INTO app.skew SELECT 1000000000000 + g, 's' || g FROM generate_series(1, 1000) g;
-- 복합 PK (숫자 선두 컬럼) — 선두 컬럼으로 분할
CREATE TABLE app.events (dev int, seq int, val text, PRIMARY KEY (dev, seq));
INSERT INTO app.events SELECT g % 50, g, 'e' || g FROM generate_series(1, 25000) g;
-- 문자 PK 대형 테이블 — 바이트 순서로 분할. 정렬 규칙마다 순서가 달라지는 값(대소문자, 기호, 한글)을 섞음
CREATE TABLE app.textpk (code varchar(20) PRIMARY KEY, v int);
INSERT INTO app.textpk SELECT (ARRAY['C', 'c', 'C-', 'b_', 'C한'])[1 + g % 5] || lpad(g::text, 8, '0'), g FROM generate_series(1, 25000) g;
-- CHAR(n) 복합 PK 의 문자 선두 컬럼 (뒤 공백, 중복값)
CREATE TABLE app.chrpk (br char(8), seq int, v text, PRIMARY KEY (br, seq));
INSERT INTO app.chrpk SELECT (ARRAY['A1', 'a1', 'B', 'B-1', 'b'])[1 + g % 5] || (g % 40), g, 'v' || g FROM generate_series(1, 25000) g;
-- 한글로만 된 문자 PK — ASCII 경계를 만들 수 없어 1청크, WARN 대상
CREATE TABLE app.korpk (code varchar(30) PRIMARY KEY, v int);
INSERT INTO app.korpk SELECT '가나' || g, g FROM generate_series(1, 25000) g;
-- SPLIT_COLS: 문자 PK 대형 테이블을 시각 컬럼으로 분할 (일부 NULL, 밀리초 포함)
CREATE TABLE app.logs (lid varchar(20) PRIMARY KEY, created timestamp, msg text);
INSERT INTO app.logs
SELECT 'L' || lpad(g::text, 8, '0'),
       CASE WHEN g % 1000 = 0 THEN NULL ELSE timestamp '2024-01-01' + g * interval '1 minute' + (g % 7) * interval '1 millisecond' END,
       'm' || g
  FROM generate_series(1, 25000) g;
-- SPLIT_COLS: PK 없는 대형 테이블을 숫자 컬럼(중복값, NULL 있음)으로 분할
CREATE TABLE app.meas (grp int, v numeric);
INSERT INTO app.meas SELECT CASE WHEN g % 997 = 0 THEN NULL ELSE g / 3 END, g * 0.5 FROM generate_series(1, 25000) g;
SQL

cat >"$WORK/pgmover.conf" <<CONF
PGDATABASE=pgmover_st_tgt
SRC_TYPE=postgres
SRC_PG_HOST=${PGHOST:-/tmp}
SRC_PG_PORT=${PGPORT:-5432}
SRC_PG_DBNAME=pgmover_st_src
SRC_USER=${PGUSER:-postgres}
SRC_SCHEMAS='app'
SCHEMA_MAP='app:app_new'
JOBS=4
CHUNK_ROWS=10000
VERIFY_MODE=full
PROGRESS_SEC=60
SPLIT_COLS='app.logs:created,app.meas:grp'
CONF
export PGMOVER_CONF="$WORK/pgmover.conf"
export PGMOVER_LANG=ko      # 아래에서 화면 문구를 확인하므로 고정
M="$BASE/pgmover.sh"
cd "$WORK"

echo "== 0. 옛 이름(pgmig) =="
check "pgmig.sh 로 실행" "$(bash "$BASE/pgmig.sh" version)" "$(bash "$M" version)"
check "PGMIG_LANG" "$(env -u PGMOVER_LANG PGMIG_LANG=en bash "$BASE/pgmig.sh" --help | head -1 | cut -c1-6)" "Usage:"
mkdir -p "$WORK/old/conf"; cp -r "$BASE"/*.sh "$BASE/sql" "$WORK/old/"; cp "$WORK/pgmover.conf" "$WORK/old/conf/pgmig.conf"
tq "CREATE SCHEMA pgmig" >/dev/null
for c in install status cleanup; do
  rc=0; (unset PGMOVER_CONF; bash "$WORK/old/pgmover.sh" $c --no-log) >"$WORK/old.out" 2>&1 || rc=$?
  check "$c: 옛 이름으로 설치한 DB 면 멈춤 (conf/pgmig.conf 사용)" "$rc $(grep -c 'PGMOVER-3024' "$WORK/old.out")" "1 1"
done
check "아무것도 만들지 않음" "$(tq "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pgmover%'")" 0
tq "DROP SCHEMA pgmig" >/dev/null

echo "== 0. 접속 실패 / 언어 / 로그 =="
has() { if grep -qE -- "$2" "$3"; then ok "$1"; else bad "$1"; cat "$3"; fi; }      # $1=이름 $2=패턴 $3=파일
hasnt() { if grep -qE -- "$2" "$3"; then bad "$1"; grep -E -- "$2" "$3" | head -5; else ok "$1"; fi; }
korean() { LC_ALL=C grep -qP '[\xEA-\xED][\x80-\xBF]{2}' "$1" && echo yes || echo no; }            # 로케일과 상관없이 한글이 있는지
sed -e '/^PGDATABASE/d' "$PGMOVER_CONF" >"$WORK/dead.conf"
printf 'PGHOST=127.0.0.1\nPGPORT=1\nPGPASSWORD=secret-pw\nPGDATABASE=x\nSRC_PASSWORD=secret-src\nLOG_DIR=%s/deadlog\n' "$WORK" >>"$WORK/dead.conf"
for c in install status cleanup; do
  rc=0; PGMOVER_CONF="$WORK/dead.conf" bash "$M" $c >"$WORK/dead.out" 2>&1 || rc=$?
  check "$c: 접속 실패 종료 코드" "$rc" 1
  has "$c: 접속 실패로 안내" "접속 실패.*PGMOVER-1001" "$WORK/dead.out"
  hasnt "$c: 미설치로 잘못 안내하지 않음" "설치되어 있지|미설치" "$WORK/dead.out"
done
DL=$(ls "$WORK"/deadlog/pgmover_*.log)
has "로그: 오류 번호 + 영어" "ERROR PGMOVER-1001 cannot connect" "$DL"
has "로그: psql 오류 원문" "ERROR PGMOVER-9001 psql: error" "$DL"
has "로그: 종료 기록" "end command=install result=failed rc=1" "$DL"
hasnt "로그: 비밀번호 없음" "secret-" "$DL"
check "로그에 한글" "$(korean "$DL")" no
check "로그 권한" "$(stat -c '%a %a' "$WORK/deadlog" "$DL" | tr '\n' ' ')" "700 700 600 600 "
env -u PGMOVER_LANG -u LC_ALL -u LC_CTYPE LANG=C bash "$M" --help >"$WORK/h_en.txt"
check "LANG=C 도움말에 한글" "$(korean "$WORK/h_en.txt")" no
env -u PGMOVER_LANG -u LC_ALL -u LC_CTYPE LANG=ko_KR.UTF-8 bash "$M" help >"$WORK/h_ko.txt"
check "UTF-8 도움말에 한글" "$(korean "$WORK/h_ko.txt")" yes
check "두 언어 도움말의 명령 수" "$(grep -cE '^  [a-z]+ .*  ' "$WORK/h_en.txt")" "$(grep -cE '^  [a-z]+ .*  ' "$WORK/h_ko.txt")"
PGMOVER_CONF="$WORK/dead.conf" bash "$M" status --lang en --no-log >"$WORK/en.out" 2>&1 || true
check "--lang en 오류에 한글" "$(korean "$WORK/en.out")" no
n=$(wc -l <"$DL"); check "--no-log 는 기록 안 함" "$(PGMOVER_CONF="$WORK/dead.conf" bash "$M" status --no-log >/dev/null 2>&1; wc -l <"$DL")" "$n"
sed 's#^LOG_DIR=.*#LOG_DIR=/proc/nope#' "$WORK/dead.conf" >"$WORK/dead2.conf"
PGMOVER_CONF="$WORK/dead2.conf" bash "$M" status >"$WORK/nolog.out" 2>&1 || rc=$?
has "로그를 못 만들어도 계속 진행" "PGMOVER-1001" "$WORK/nolog.out"

echo "== install / analyze =="
"$M" install
"$M" analyze
check "이관 대상 테이블 수" "$(tq "SELECT count(*) FROM pgmover.tables WHERE migrate")" 14
check "미지원 타입(배열) 테이블 제외" "$(tq "SELECT migrate FROM pgmover.tables WHERE src_table = 'arr'")" f
check "PK 없는 테이블 경고" "$(tq "SELECT count(*) FROM pgmover.issues WHERE level = 'WARN' AND object = 'app.nopk'")" 1

# postgres 플러그인이 수집하지 않는 객체 종류는 정규화 테이블에 직접 넣어서 DDL 생성/실행 경로를 점검
tq "INSERT INTO pgmover.indexes (table_id, name, is_unique, cols, descs)
      SELECT id, 'orders_cust_created_ix', false, '{cust,created}', '{f,t}' FROM pgmover.tables WHERE src_table = 'orders';
    INSERT INTO pgmover.constraints (table_id, name, ctype, cols, ref_schema, ref_table, ref_cols, on_delete)
      SELECT id, 'orders_cust_fk', 'f', '{cust}', 'app', 'customers', '{id}', 'CASCADE' FROM pgmover.tables WHERE src_table = 'orders';
    INSERT INTO pgmover.constraints (table_id, name, ctype, expr)
      SELECT id, 'orders_amount_ck', 'c', 'amount >= 0' FROM pgmover.tables WHERE src_table = 'orders';
    INSERT INTO pgmover.constraints (table_id, name, ctype, expr)
      SELECT id, 'orders_bad_ck', 'c', 'no_such_func(amount) > 0' FROM pgmover.tables WHERE src_table = 'orders';
    INSERT INTO pgmover.sequences (src_schema, name, tgt_schema, inc, minv, maxv, startv, cache, cycle)
      VALUES ('app', 'order_seq', 'app_new', 1, 1, 9999999999999999999999999999, 300001, 20, false);
    UPDATE pgmover.columns SET tgt_default = '0' WHERE tgt_col = 'amount'" >/dev/null

echo "== schema / data =="
"$M" schema
check "orders 청크 수" "$(tq "SELECT count(*) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'orders'")" 10
check "skew 청크 수 (분위수 분할)" "$(tq "SELECT count(*) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'skew'")" 3
check "events 청크 수 (복합 PK 선두 컬럼 분할)" "$(tq "SELECT count(*) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'events'")" 3
check "ASCII 경계를 못 만드는 문자 PK 는 1청크 + 경고" "$(tq "SELECT count(*) FROM pgmover.issues WHERE level = 'WARN' AND object = 'app.korpk' AND msg LIKE '%1청크%'")" 1
tcnt() { tq "SELECT count(*) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = '$1' ${2:+AND $2}"; }
check "문자 PK 자동 분할 (textpk)" "$(tcnt textpk "k.split_kind = 'text' AND k.pk_col = 'code'")" 3
check "CHAR 복합 PK 선두 컬럼 분할 (chrpk)" "$(tcnt chrpk "k.split_kind = 'text' AND k.pk_col = 'br'")" 3
check "SPLIT_COLS 시각 컬럼 분할 (logs)" "$(tcnt logs "k.split_kind = 'time' AND k.pk_col = 'created'")" 3
check "SPLIT_COLS 숫자 컬럼 분할 (PK 없는 meas)" "$(tcnt meas "k.split_kind = 'num' AND k.pk_col = 'grp'")" 3
check "SPLIT_COLS 테이블은 1청크 경고 없음" "$(tq "SELECT count(*) FROM pgmover.issues WHERE level = 'WARN' AND object IN ('app.logs', 'app.meas') AND msg LIKE '%1청크%'")" 0
check "첫 청크가 NULL 값 포함" "$(tq "SELECT pgmover.cond(pk_col, lo, hi, split_kind) LIKE '%created IS NULL%' FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'logs' AND k.lo IS NULL")" t

echo "== 마감 시각 (graceful stop) =="
# orders 청크마다 0.7초 걸리게 (target 문장 트리거) -> 시간 안에 일부만 끝나는 상황 재현. JOBS=1 로 결정적으로
tq "CREATE FUNCTION public.pgmover_slow() RETURNS trigger LANGUAGE plpgsql AS \$\$ BEGIN PERFORM pg_sleep(0.7); RETURN NULL; END \$\$;
    CREATE TRIGGER pgmover_slow AFTER INSERT ON app_new.orders FOR EACH STATEMENT EXECUTE FUNCTION public.pgmover_slow()" >/dev/null
{ cat "$WORK/pgmover.conf"; echo "JOBS=1"; } >"$WORK/pgmover1.conf"
{ cat "$WORK/pgmover1.conf"; echo "MAX_MINUTES=5"; echo "STOP_BEFORE_MIN=10"; } >"$WORK/pgmover2.conf"
rc=0; PGMOVER_CONF="$WORK/pgmover2.conf" "$M" data >"$WORK/dl0.log" 2>&1 || rc=$?
check "conf MAX_MINUTES < STOP_BEFORE_MIN: 시작 안 함 (종료코드 3)" "$rc" 3
check "  적재된 청크 없음" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE status <> 'pending'")" 0
DL=$(date -d '+4 seconds' '+%F %T'); DL_EPOCH=$(date -d "$DL" +%s)
rc=0; PGMOVER_CONF="$WORK/pgmover1.conf" "$M" data --until "$DL" --stop-before 0 >"$WORK/dl1.log" 2>&1 || rc=$?
END_EPOCH=$(date +%s.%N)
check "--until 마감: 종료코드 3" "$rc" 3
grep -q "마감으로 멈춤" "$WORK/dl1.log" && ok "마감 메시지" || { bad "마감 메시지 없음"; cat "$WORK/dl1.log"; }
OD=$(tcnt orders "k.status = 'done'"); OP=$(tcnt orders "k.status = 'pending'")
[ "$OD" -ge 2 ] && [ "$OP" -ge 1 ] && ok "orders 일부만 적재 (done $OD / pending $OP)" || bad "orders 부분 적재 아님: done $OD pending $OP"
check "  running/failed 로 남은 청크 없음 (진행 중 청크는 커밋)" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE status IN ('running', 'failed')")" 0
check "  적재 건수 = 완료 청크 rows 합 (반쪽 적재 없음)" "$(tq "SELECT count(*) FROM app_new.orders")" \
      "$(tq "SELECT sum(rows) FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'orders' AND k.status = 'done'")"
# 명령 종료는 진행 표시 폴링(1초) + 결과 출력만큼 늦을 수 있음. 청크 자체가 마감 전에 끝났는지는 아래 항목에서 봄
awk -v e="$END_EPOCH" -v d="$DL_EPOCH" 'BEGIN { exit !(e <= d + 3.0) }' && ok "마감 직후 명령 종료 (+3초 이내)" || bad "마감 초과 종료: end=$END_EPOCH deadline=$DL_EPOCH"
# orders 만 봄: 완료 청크가 없는 테이블은 예측할 평균이 없어서 마감 직전에도 첫 청크를 시작함 (몇 ms 넘겨 끝날 수 있음)
check "  평균 소요시간 안에 못 끝날 orders 청크는 시작 안 함 (마감 후 끝난 orders 청크 없음)" \
      "$(tcnt orders "k.status = 'done' AND k.finished > to_timestamp($DL_EPOCH)")" 0
OID=$(tq "SELECT id FROM pgmover.tables WHERE src_table = 'orders'")
[ "$(tq "SELECT count(*) FROM pgmover.tasks WHERE status = 'done' AND table_id > $OID")" -gt 0 ] \
  && ok "남은 시간에 짧은 다른 테이블 청크는 계속 진행" || bad "다른 테이블 청크가 진행되지 않음"
tq "DROP TRIGGER pgmover_slow ON app_new.orders; DROP FUNCTION public.pgmover_slow()" >/dev/null
"$M" data
check "다음 실행에서 남은 청크 이어서 완료" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE status <> 'done'")" 0
check "orders 적재 건수" "$(tq "SELECT count(*) FROM app_new.orders")" 100000
SKEW_MAX=$(tq "SELECT max(n) FROM (SELECT (SELECT count(*) FROM app_new.skew s WHERE (k.lo IS NULL OR s.id >= k.lo) AND (k.hi IS NULL OR s.id < k.hi)) n
                FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'skew') x")
[ "$SKEW_MAX" -le 11000 ] && ok "skew 청크 최대 ${SKEW_MAX}행 (균등 분할이면 29000)" || bad "skew 청크 불균형: 최대 ${SKEW_MAX}행"
check "events 적재 건수" "$(tq "SELECT count(*) FROM app_new.events")" 25000
check "textpk/chrpk/korpk 적재 건수" "$(tq "SELECT (SELECT count(*) FROM app_new.textpk) || '/' || (SELECT count(*) FROM app_new.chrpk) || '/' || (SELECT count(*) FROM app_new.korpk)")" "25000/25000/25000"
TXT_MAX=$(tq "SELECT max(rows) FROM pgmover.tasks WHERE split_kind = 'text'")
[ "$TXT_MAX" -le 12000 ] && ok "문자 PK 청크 최대 ${TXT_MAX}행" || bad "문자 PK 청크 불균형: 최대 ${TXT_MAX}행"
check "logs 적재 건수 (NULL 시각 포함)" "$(tq "SELECT count(*) FROM app_new.logs")" 25000
check "meas 적재 건수 (PK 없음, NULL 포함)" "$(tq "SELECT count(*) FROM app_new.meas")" 25000
check "대소문자 혼용 이름 유지" "$(tq "SELECT count(*) FROM app_new.\"MixedCase\" WHERE \"Val\" IS NOT NULL")" 300

echo "== index / verify / fk =="
"$M" index
check "PK 생성" "$(tq "SELECT count(*) FROM pg_constraint WHERE contype = 'p' AND connamespace = 'app_new'::regnamespace")" 12
check "인덱스(DESC) 생성" "$(tq "SELECT count(*) FROM pg_indexes WHERE indexname = 'orders_cust_created_ix' AND indexdef LIKE '%created DESC%'")" 1
check "시퀀스 다음 값" "$(tq "SELECT nextval('app_new.order_seq')")" 300001
check "실패 DDL 은 기록만 하고 진행" "$(tq "SELECT count(*) FROM pgmover.ddl WHERE status = 'failed' AND object LIKE '%orders_bad_ck'")" 1
"$M" verify full
check "full 검증 전 청크 OK" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE v_status IS DISTINCT FROM 'ok'")" 0
"$M" fk
check "FK 생성" "$(tq "SELECT count(*) FROM pg_constraint WHERE conname = 'orders_cust_fk'")" 1

echo "== 일부러 target 을 망가뜨린 뒤 탐지되는지 =="
tq "DELETE FROM app_new.orders WHERE id = 30000;                      -- 행 누락
    UPDATE app_new.orders SET memo = '변조' WHERE id = 150003;         -- 값 변조 (건수는 그대로)
    UPDATE app_new.orders SET amount = amount + 0.01 WHERE id = 270000; -- 숫자 1틱 차이
    INSERT INTO app_new.nopk VALUES (1, 'extra');                      -- 행 초과
    UPDATE app_new.codes SET name = NULL WHERE code = '007';           -- NULL 로 바뀜
    UPDATE app_new.pairs SET v = v WHERE a = 1" >/dev/null
"$M" verify count >/dev/null 2>&1 && bad "count 검증이 불일치를 못 잡음" || ok "count 검증: 불일치 탐지"
check "count 모드가 잡는 청크 (건수 차이만)" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE v_status = 'mismatch'")" 2
"$M" verify full >/dev/null 2>&1 && bad "full 검증이 불일치를 못 잡음" || ok "full 검증: 불일치 탐지"
check "full 모드가 잡는 청크 (값 변조 포함)" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE v_status = 'mismatch'")" 5
T=$(tq "SELECT k.id FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'orders' AND k.v_status = 'mismatch' ORDER BY k.id LIMIT 1")
check "diff: 누락 행 PK 지목" "$(tq "SELECT pk || ' ' || kind FROM pgmover.diff($T)")" "(30000) target 에 없음"
"$M" cleanup >/dev/null 2>&1 && bad "불일치 상태인데 cleanup 이 됨" || ok "불일치 상태에서 cleanup 거부"

echo "== repair =="
"$M" repair
check "repair 후 전 청크 OK" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE v_status IS DISTINCT FROM 'ok'")" 0
check "repair 후 orders 건수" "$(tq "SELECT count(*) FROM app_new.orders")" 100000
check "repair 후 nopk 건수" "$(tq "SELECT count(*) FROM app_new.nopk")" 5000

echo "== repair 후 FK 고아 행 검사 =="
# 소스에서 부모(customers 5) 삭제 → 타깃 customers 청크 불일치 → repair(FK 끈 상태로 재적재) → 자식 orders 가 고아
"${P[@]}" -d pgmover_st_src -c "DELETE FROM app.customers WHERE id = 5"
"$M" verify full >/dev/null 2>&1 || true
"$M" repair > "$WORK/repair_fk.log" 2>&1 || true
grep -q "FK 고아 행 발견" "$WORK/repair_fk.log" && ok "repair 후 FK 고아 행 경고" || { bad "FK 고아 경고 없음"; cat "$WORK/repair_fk.log"; }
check "고아 행 수 (cust=5 인 orders)" "$(tq "SELECT orphans FROM pgmover.fk_orphans(ARRAY(SELECT id FROM pgmover.tables WHERE src_table = 'customers')) WHERE fk = 'orders_cust_fk'")" \
      "$("${P[@]}" -d pgmover_st_tgt -At -c "SELECT count(*) FROM app_new.orders WHERE cust = 5")"
check "고아 경고가 이슈로 기록" "$(tq "SELECT count(*) FROM pgmover.issues WHERE level = 'WARN' AND object = 'repair' AND msg LIKE 'orders_cust_fk%'")" 1
# 원상복구: 소스에 다시 넣고 repair → 고아 없음
"${P[@]}" -d pgmover_st_src -c "INSERT INTO app.customers VALUES (5, 'cust5')"
"$M" verify full >/dev/null 2>&1 || true
"$M" repair > "$WORK/repair_fk2.log" 2>&1
grep -q "FK 고아 행 없음" "$WORK/repair_fk2.log" && ok "부모 복구 후 고아 없음" || bad "복구 후에도 고아"

echo "== 중단된 청크(세션 죽음 = 적재 롤백 + running 상태로 남음) 재시도 =="
tq "TRUNCATE app_new.codes;
    UPDATE pgmover.tasks SET status = 'running' WHERE table_id = (SELECT id FROM pgmover.tables WHERE src_table = 'codes')" >/dev/null
"$M" data
check "재시도 후 codes 건수" "$(tq "SELECT count(*) FROM app_new.codes")" 200
"$M" cleanup >/dev/null 2>&1 && bad "미검증 청크가 있는데 cleanup 이 됨" || ok "미검증 상태에서 cleanup 거부"
"$M" verify full

echo "== 이관 기간 중 소스 변경 (sync: 범위 밖 신규 행 + verify/redo) =="
sq() { "${P[@]}" -d pgmover_st_src -At -c "$1"; }
sq "UPDATE app.orders SET memo = '소스 변경' WHERE id = 150003;              -- 기존 범위 안 값 변경
    DELETE FROM app.orders WHERE id = 60000;                                -- 기존 범위 안 삭제
    INSERT INTO app.orders (id, cust, amount, memo, created, note, ratio)   -- PK 최대값 밖 신규 15000행 (> CHUNK_ROWS)
      SELECT 300000 + g * 3, 1 + g % 500, g, 'new', now(), 'n', 1 FROM generate_series(1, 15000) g;
    INSERT INTO app.logs SELECT 'N' || lpad(g::text, 8, '0'), timestamp '2030-01-01' + g * interval '1.5 second', 'new'
      FROM generate_series(1, 500) g;                                       -- 시각 범위 밖 신규
    INSERT INTO app.logs VALUES ('NNULL', NULL, 'null 시각');               -- NULL -> 첫 청크
    INSERT INTO app.meas SELECT 100000 + g, g FROM generate_series(1, 300) g;
    INSERT INTO app.textpk VALUES ('zzz-new', 1), ('A-first', 2), ('C한글new', 3);  -- 문자 PK: 끝 / 처음 / 중간에 신규
    UPDATE app.chrpk SET v = 'chg' WHERE br = 'B-12' AND seq = (SELECT min(seq) FROM app.chrpk WHERE br = 'B-12');
    UPDATE app.meas SET v = v + 1 WHERE grp = 5                             -- PK 없는 테이블 값 변경" >/dev/null
TAIL=$(tq "SELECT k.id FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'orders' AND k.hi IS NULL")
TAIL_FIN=$(tq "SELECT finished FROM pgmover.tasks WHERE id = $TAIL")
NTASK=$(tq "SELECT count(*) FROM pgmover.tasks")
rc=0; "$M" sync --max-minutes 0 >"$WORK/sync0.log" 2>&1 || rc=$?
check "sync 마감 지남: 종료코드 3, 아무것도 안 함" "$rc/$(tq "SELECT count(*) FROM pgmover.tasks")" "3/$NTASK"
"$M" status >/dev/null
rc=0; "$M" sync >"$WORK/sync.log" 2>&1 || rc=$?
check "sync 종료코드" "$rc" 0
[ $rc -eq 0 ] || cat "$WORK/sync.log"
check "sync 후 전 청크 검증 OK" "$(tq "SELECT count(*) FROM pgmover.tasks WHERE status <> 'done' OR v_status IS DISTINCT FROM 'ok'")" 0
check "orders 마지막 청크를 적재된 최대값 다음에서 닫음" "$(tq "SELECT hi FROM pgmover.tasks WHERE id = $TAIL")" 300001
check "  닫은 청크는 재적재하지 않음" "$(tq "SELECT finished FROM pgmover.tasks WHERE id = $TAIL")" "$TAIL_FIN"
check "  신규 15000행 -> CHUNK_ROWS 단위 새 청크 2개" "$(tcnt orders "k.lo >= 300001")" 2
check "orders 건수 = 소스" "$(tq "SELECT count(*) FROM app_new.orders")" "$(sq "SELECT count(*) FROM app.orders")"
check "  기존 범위 안 변경 반영 (verify -> redo)" "$(tq "SELECT memo FROM app_new.orders WHERE id = 150003")/$(tq "SELECT count(*) FROM app_new.orders WHERE id = 60000")" "소스 변경/0"
check "logs 시각 범위 밖 신규 -> 새 청크 1개 (time)" "$(tcnt logs)" 4
check "  닫은 경계 = 적재된 최대 시각 + 1µs" "$(tq "SELECT lo = extract(epoch FROM timestamp '2024-01-01' + 24999 * interval '1 minute' + interval '2 ms') + 0.000001
                                              FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE t.src_table = 'logs' AND k.hi IS NULL")" t
check "logs 건수 = 소스 (NULL 시각 행 포함)" "$(tq "SELECT count(*) FROM app_new.logs")" "$(sq "SELECT count(*) FROM app.logs")"
check "meas 건수/합계 = 소스 (PK 없음)" "$(tq "SELECT count(*) || '/' || sum(v) FROM app_new.meas")" "$(sq "SELECT count(*) || '/' || sum(v) FROM app.meas")"
H="SELECT sum(hashtextextended(x::text, 0)) FROM"
check "전 컬럼 해시 = 소스 (orders/logs/meas)" \
      "$(tq "$H app_new.orders x")/$(tq "$H app_new.logs x")/$(tq "$H app_new.meas x")" \
      "$(sq "$H app.orders x")/$(sq "$H app.logs x")/$(sq "$H app.meas x")"
check "문자 PK 테이블 해시 = 소스 (textpk/chrpk)" "$(tq "$H app_new.textpk x")/$(tq "$H app_new.chrpk x")" "$(sq "$H app.textpk x")/$(sq "$H app.chrpk x")"
rc=0; "$M" sync >"$WORK/sync2.log" 2>&1 || rc=$?
check "변경 없을 때 sync 재실행: 새 청크/재적재 없음" "$rc/$(grep -c '재이관 (해당' "$WORK/sync2.log" || true)" "0/0"

echo "== 실행 로그 =="
L=$(ls "$WORK"/pgmover_log/pgmover_*.log)
check "전체 흐름 로그에 한글" "$(korean "$L")" no
has "로그: 단계 결과" "INFO +chunks [0-9]+/[0-9]+ done, 0 failed" "$L"
has "로그: 불일치 청크 상세" "ERROR +task [0-9]+ app_new\.[a-z]+: load=done verify=mismatch source=[0-9]+ target=[0-9]+" "$L"
has "로그: 마감 종료" "result=deadline rc=3" "$L"
"$M" verify full >/dev/null 2>&1 & p=$!
sleep 0.5; kill -TERM $p; rc=0; wait $p 2>/dev/null || rc=$?
check "중단하면 성공으로 기록하지 않음" "$([ $rc -ne 0 ] && echo 실패)/$(tail -1 "$L" | grep -o 'result=[a-z]*')" "실패/result=interrupted"
sleep 2; "$M" verify full >/dev/null
# 정리되지 않은 상태의 오류: pgmover 안에서 낸 오류(번호), 데이터 값이 섞인 SQL 오류(가림)
"$M" analyze >/dev/null 2>"$WORK/an.out" || true
has "DB 안에서 낸 오류도 한국어 + 번호" "이미 schema/data 단계가 진행됨" "$WORK/an.out"
has "  로그에는 영어" "ERROR PGMOVER-3020 schema/data already started" "$L"
"$M" analyze --lang en >/dev/null 2>"$WORK/an.out" || true
check "  --lang en 이면 한글" "$(korean "$WORK/an.out")" no
printf 'ERROR:  invalid input syntax for type integer: "customer-secret"\nDETAIL:  Key (id)=(999) exists.\n' >"$WORK/v.txt"
check "로그용 값 가림" "$(bash -c "$(sed -n '/^mask()/p' "$M"); mask" <"$WORK/v.txt" | head -1)" 'ERROR:  invalid input syntax for type integer: "***"'

echo "== report / cleanup =="
"$M" report "$WORK/report.txt"
check "리포트 생성" "$(grep -c '== 2. 테이블별 결과 ==' "$WORK/report.txt")" 1
cp "$WORK/report.txt" /tmp/pgmover_selftest_report.txt
"$M" cleanup
check "cleanup 후 임시 인덱스(pgmover_tx_*) 없음" "$(tq "SELECT count(*) FROM pg_indexes WHERE indexname LIKE 'pgmover_tx%'")" 0
check "cleanup 후 pgmover 스키마" "$(tq "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pgmover%'")" 0
check "cleanup 후 foreign server" "$(tq "SELECT count(*) FROM pg_foreign_server")" 0
check "cleanup 후 postgres_fdw 확장" "$(tq "SELECT count(*) FROM pg_extension WHERE extname = 'postgres_fdw'")" 0
check "cleanup 후 데이터는 그대로" "$(tq "SELECT count(*) FROM app_new.orders")" 114999

"${P[@]}" -d postgres -c "DROP DATABASE pgmover_st_src" -c "DROP DATABASE pgmover_st_tgt"
rm -rf "$WORK"
echo
echo "결과: PASS $pass / FAIL $fail"
[ "$fail" -eq 0 ]
