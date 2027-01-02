#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# 채점기(bench/fingerprint_pg.sql) 자체 점검 — 오라클 없이
#   "정답" 스키마의 지문을 만들고, 그대로 복사한 스키마는 전부 OK, 일부러 망가뜨린 스키마는
#   망가뜨린 곳만 DIFF / MISSING / ERROR / ROUNDED 로 나오는지 확인. 오라클 CSV 형식 \copy 도 확인
#   전제: PGHOST/PGPORT/PGUSER (superuser)
set -uo pipefail
BASE="$(cd "$(dirname "$0")/.." && pwd)"
DB=bench_fp_selftest
P=(psql -X -q -v ON_ERROR_STOP=1)
pass=0; fail=0
ok()  { echo "  [PASS] $1"; pass=$((pass + 1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail + 1)); }
q() { "${P[@]}" -d $DB -At -c "$1"; }
chk() { local v; v=$(q "$2"); if [ "$v" = "$3" ]; then ok "$1 ($v)"; else bad "$1: 기대=[$3] 실제=[$v]"; fi; }

"${P[@]}" -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB"
"${P[@]}" -d $DB -f "$BASE/bench/fingerprint_pg.sql"
"${P[@]}" -d $DB <<'SQL'
CREATE SCHEMA truth;
CREATE TABLE truth.t_text (id int PRIMARY KEY, vc varchar(10), ch char(10), txt text);
INSERT INTO truth.t_text VALUES
 (1, '가나다', '한글', 'a' || chr(13) || chr(10) || 'b'), (2, NULL, 'x  ', '\N'), (3, 'emoji 😀', NULL, 'C:\temp'),
 (4, '  양쪽  ', '   ', repeat('가', 1333)), (5, 'e' || U&'\0301', 'ABCDEFGHIJ', NULL);
CREATE TABLE truth.t_num (id int PRIMARY KEY, n38 numeric(38), n_any numeric, n19 numeric(19), bf real, bd double precision);
INSERT INTO truth.t_num VALUES
 (1, 99999999999999999999999999999999999999, 1e-130, 9999999999999999999, 'NaN', 'Infinity'),
 (2, -1, 9.99e125, 1, 3.4028235e38, 4.9e-324), (3, NULL, 0.3, NULL, '-Infinity', -0.0), (4, 5, NULL, 2, 1.5, 1.7976931348623157e308);
CREATE TABLE truth.t_time (id int PRIMARY KEY, d timestamp(0), t6 timestamp(6), tz timestamptz, iym interval, ids interval);
INSERT INTO truth.t_time VALUES
 (1, '4712-01-01 BC', '0001-01-01 BC 23:59:59.5', '2024-11-03 01:30:00-04', '-9999 years -11 months', '-99999 days -23:59:59.999999'),
 (2, '1582-10-04', '1582-10-15 00:00:00.000001', '2024-01-01 00:00:00+14', '1 year', '00:00:00.000001'),
 (3, '9999-12-31 23:59:59', '9999-12-31 23:59:59.999999', NULL, NULL, '99999 days 23:59:59.999999');
CREATE TABLE truth.t_bin (id int PRIMARY KEY, b bytea);
INSERT INTO truth.t_bin VALUES (1, '\x00ff7f80'), (2, ''), (3, NULL), (4, decode(repeat('ab', 3000), 'hex'));
CREATE TABLE truth.t_gone (id int);
INSERT INTO bench_fp.ora SELECT * FROM bench_fp.fingerprint('truth', 'ORA');
-- 그대로 복사 (전부 OK 여야 함)
CREATE SCHEMA good;
CREATE TABLE good.t_text (LIKE truth.t_text INCLUDING ALL); INSERT INTO good.t_text SELECT * FROM truth.t_text;
CREATE TABLE good.t_num  (LIKE truth.t_num  INCLUDING ALL); INSERT INTO good.t_num  SELECT * FROM truth.t_num;
CREATE TABLE good.t_time (LIKE truth.t_time INCLUDING ALL); INSERT INTO good.t_time SELECT * FROM truth.t_time;
CREATE TABLE good.t_bin  (LIKE truth.t_bin  INCLUDING ALL); INSERT INTO good.t_bin  SELECT * FROM truth.t_bin;
CREATE TABLE good.t_gone (id int);
-- 망가뜨린 복사: 툴들이 실제로 내는 종류의 오류
CREATE SCHEMA bad;
CREATE TABLE bad.t_text (id int, vc text, ch char(10), txt text);                       -- 타입이 달라도 값이 같으면 OK
INSERT INTO bad.t_text SELECT id, coalesce(vc, ''), ch, replace(txt, chr(13), '') FROM truth.t_text;  -- NULL -> '', CR 제거
CREATE TABLE bad.t_num (id int, n38 text, n_any numeric, n19 bigint, bf real);  -- n38 은 text 로, bd 컬럼 빠짐
INSERT INTO bad.t_num SELECT id, n38, n_any, CASE WHEN n19 > 9223372036854775807 THEN NULL ELSE n19 END, bf FROM truth.t_num;
CREATE TABLE bad.t_time (id int, d timestamp(0), t6 timestamp(6), tz timestamp, iym interval, ids interval);  -- tz 를 시간대 없이
INSERT INTO bad.t_time SELECT id, d, t6, tz AT TIME ZONE 'Asia/Seoul', iym, ids FROM truth.t_time;
CREATE TABLE bad.t_bin (id int, b oid);                                                 -- BLOB -> large object
INSERT INTO bad.t_bin SELECT id, NULL FROM truth.t_bin;
-- bad.t_gone 없음
SQL

echo "== 그대로 복사한 스키마"
chk "전부 OK"            "SELECT count(*) FILTER (WHERE status <> 'OK') FROM bench_fp.compare('good')" 0
chk "지표 개수"          "SELECT count(*) FROM bench_fp.compare('good')" "$(q "SELECT count(*) FROM bench_fp.ora")"

echo "== 망가뜨린 스키마"
st() { q "SELECT status FROM bench_fp.compare('bad') WHERE tab = '$1' AND col IS NOT DISTINCT FROM $2 AND metric = '$3'"; }
s() { local v; v=$(st "$2" "$3" "$4"); if [ "$v" = "$5" ]; then ok "$1 ($v)"; else bad "$1: 기대=$5 실제=$v"; fi; }
s "NULL -> '' 를 nn 으로 잡음"            t_text "'vc'"  nn    DIFF
s "  같은 컬럼 len 은 그대로 (빈 문자열 길이 0)" t_text "'vc'" len OK
s "  '' 로 바뀐 값은 hash 도 다름"         t_text "'vc'"  hash  DIFF
s "타입이 text 로 바뀌어도 값이 같으면 OK"  t_num  "'n38'" sum   OK
s "CR 제거를 hash 로 잡음"                t_text "'txt'" hash  DIFF
s "CR 제거를 len 으로 잡음"               t_text "'txt'" len   DIFF
s "CHAR 뒤 공백 비교는 OK"                t_text "'ch'"  chash OK
s "bigint 넘는 값 손실 (nn)"              t_num  "'n19'" nn    DIFF
s "빠진 컬럼"                             t_num  "'bd'"  nn    MISSING_COL
s "NaN 유지"                              t_num  "'bf'"  nan   OK
s "시간대 잃음 (UTC 날짜/초)"             t_time "'tz'"  usod  DIFF
s "기원전 날짜 표기"                      t_time "'d'"   ymd   OK
s "BLOB -> oid 는 ERROR"                  t_bin  "'b'"   bhead ERROR
s "없는 테이블"                           t_gone NULL    rows  MISSING_TAB

echo "== 반올림 (TIMESTAMP(9) -> 6) 판정"
q "UPDATE bench_fp.ora SET val = (val::numeric + 0.0000004)::text WHERE tab = 't_time' AND col = 't6' AND metric = 'sod'" >/dev/null
chk "0.4µs 차이 -> ROUNDED" "SELECT status FROM bench_fp.compare('good') WHERE tab = 't_time' AND col = 't6' AND metric = 'sod'" ROUNDED
q "UPDATE bench_fp.ora SET val = (val::numeric + 1)::text WHERE tab = 't_time' AND col = 't6' AND metric = 'sod'" >/dev/null
chk "1초 차이 -> DIFF"      "SELECT status FROM bench_fp.compare('good') WHERE tab = 't_time' AND col = 't6' AND metric = 'sod'" DIFF

echo "== 오라클 CSV (sqlplus SET MARKUP CSV ON QUOTE ON 형식) 불러오기"
W=$(mktemp -d)
cat > "$W/bench_fp_oracle.csv" <<'CSV'
"OWNER","TAB","COL","METRIC","VAL"
"PGMIG_BENCH","t_num",,"rows","4"
"PGMIG_BENCH","t_num","n38","sum","1.0E+38"
"PGMIG_BENCH","t_num","bd","fmax","1.7976931348623157E+308"
"PGMIG_BENCH","t_num","bf","fmax","3.40282347E+038"
"PGMIG_BENCH","t_num","n_any","min","1.0E-130"
"PGMIG_BENCH","#objects","table","count","5"
"PGMIG_BENCH","#sequences","s1","last","21"
CSV
q "TRUNCATE bench_fp.ora" >/dev/null
"${P[@]}" -d $DB -c "\copy bench_fp.ora FROM '$W/bench_fp_oracle.csv' CSV HEADER"
chk "불러온 행"            "SELECT count(*) FROM bench_fp.ora" 7
chk "빈 칸 = NULL (rows)"  "SELECT count(*) FROM bench_fp.ora WHERE col IS NULL" 1
chk "E+038 실수 -> NEAR"   "SELECT status FROM bench_fp.compare('good') WHERE col = 'bf' AND metric = 'fmax'" NEAR
chk "E+308 실수 -> OK"     "SELECT status FROM bench_fp.compare('good') WHERE col = 'bd' AND metric = 'fmax'" OK
# 실제 합 1e38+3 (39자리) 를 오라클은 38자리로 반올림해 1.0E+38 로 출력 -> 사실상 일치
chk "38자리 넘는 합의 오라클 반올림 -> NEAR" "SELECT status FROM bench_fp.compare('good') WHERE col = 'n38' AND metric = 'sum'" NEAR
chk "  진짜 다른 합은 DIFF" "SELECT bench_fp.judge('sum', '1.0E+38', '100000000000000000000000000000000000001000000', NULL)" DIFF
chk "1.0E-130 -> OK"       "SELECT status FROM bench_fp.compare('good') WHERE col = 'n_any' AND metric = 'min'" OK
chk "객체 수 table 5"      "SELECT status FROM bench_fp.compare_objects('good') WHERE kind = 'table'" OK
q "CREATE SEQUENCE good.s1 START 21" >/dev/null
chk "시퀀스 다음 값 >= LAST_NUMBER" "SELECT status FROM bench_fp.compare_sequences('good')" OK
q "SELECT setval('good.s1', 10, false)" >/dev/null
chk "시퀀스가 낮으면 경고" "SELECT status FROM bench_fp.compare_sequences('good')" "LOW (키 충돌 위험)"
chk "summary 합계 행"      "SELECT count(*) FROM bench_fp.summary('good') WHERE tab = '== 합계'" 1
rm -rf "$W"
"${P[@]}" -d postgres -c "DROP DATABASE $DB"
echo
echo "결과: PASS $pass / FAIL $fail"
[ "$fail" -eq 0 ]
