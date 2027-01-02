-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
-- =====================================================================
-- 소스 지문(fingerprint) 만들기 — 툴과 무관한 "정답지"
--   이관 툴의 자체 검증(pgmover verify, ora2pg TEST_DATA)은 그 툴이 읽은 값끼리 비교하므로
--   툴 자체의 변환 버그는 못 잡는다. 그래서 오라클에서 직접 계산한 컬럼별 집계값을
--   CSV 로 떨어뜨리고, PG 쪽 bench/fingerprint_pg.sql 이 같은 계산을 해서 비교한다.
--
--   실행 (05 실행 후, 이관 전. 소스가 바뀌면 다시 실행):
--     export NLS_LANG=AMERICAN_AMERICA.AL32UTF8
--     sqlplus -s system/<비번>@//<호스트>:1521/<PDB> @test/oracle/06_bench_fingerprint.sql
--     -> 현재 폴더에 bench_fp_oracle.csv  (PG 서버로 복사)
--
--   대상 스키마를 바꾸려면 아래 DEFINE FP_OWNERS (예: 'PGMIG_BENCH','PGMIG_SRC')
--
--   컬럼별 지표 (PG 이름 기준: 대문자 이름은 소문자로)
--     rows        테이블 행 수
--     nn          NULL 이 아닌 값 수            (빈 문자열을 NULL 대신 '' 로 넣는 툴을 잡음)
--     sum/min/max NUMBER / FLOAT                 (정확한 10진수 합)
--     nan/inf/fmin/fmax  BINARY_FLOAT / DOUBLE
--     len / hash  VARCHAR2 / NVARCHAR2           (글자 수 합 / 값마다 MD5 앞 8자리 합 — UTF-8 바이트 기준)
--     clen/chash  CHAR / NCHAR                   (뒤 공백 제거 후)
--     llen/lhead/ltail  CLOB / NCLOB             (길이 합 / 앞 1000자 해시 / 뒤 1000자 해시)
--     blen/bhead/bhash  BLOB(앞 2000바이트) / RAW
--     ymd / sod   DATE / TIMESTAMP               (연월일 숫자 합 / 하루 중 초 합 — 표기 기준이라 달력 차이와 무관)
--     uymd/usod   TIMESTAMP WITH (LOCAL) TIME ZONE (UTC 로 바꾼 뒤)
--     imon / isec INTERVAL YEAR TO MONTH / DAY TO SECOND
--     해시는 UTF-8 바이트 기준. 소스가 12c 이상 + AL32UTF8 이면 STANDARD_HASH, 아니면(11g 또는 KO16MSWIN949 등)
--     UTF-8 로 바꿔 해시하는 PGMIG_FP.H8_* 함수를 씀 -> DBMS_CRYPTO 권한이 필요하므로 먼저 SYSDBA 로 한 번:
--       GRANT EXECUTE ON SYS.DBMS_CRYPTO TO SYSTEM WITH GRANT OPTION
--     LONG / LONG RAW 는 함수에 못 넣어서 제외, 그 외 타입은 nn 만
-- =====================================================================
SET ECHO OFF
SET FEEDBACK OFF
SET DEFINE ON
SET VERIFY OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET SQLBLANKLINES ON
SET LINESIZE 400
WHENEVER SQLERROR CONTINUE

DEFINE FP_OWNERS = "'PGMIG_BENCH'"

ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '.,';
ALTER SESSION SET TIME_ZONE = '+00:00';

PROMPT == 지문 저장 계정 PGMIG_FP (이관 대상 스키마와 분리)
DECLARE n PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO n FROM dba_users WHERE username = 'PGMIG_FP';
  IF n = 0 THEN
    EXECUTE IMMEDIATE 'CREATE USER PGMIG_FP IDENTIFIED BY "Pgmig_2026"';
  END IF;
  EXECUTE IMMEDIATE 'GRANT UNLIMITED TABLESPACE TO PGMIG_FP';
END;
/
BEGIN EXECUTE IMMEDIATE 'DROP TABLE PGMIG_FP.FP PURGE'; EXCEPTION WHEN OTHERS THEN NULL; END;
/
CREATE TABLE PGMIG_FP.FP (OWNER VARCHAR2(128), TAB VARCHAR2(128), COL VARCHAR2(128), METRIC VARCHAR2(10), VAL VARCHAR2(400),
                          SECS NUMBER, CREATED DATE DEFAULT SYSDATE);

-- 11g(STANDARD_HASH 없음) 또는 UTF-8 이 아닌 DB 용 해시 함수. 값마다 UTF-8 로 바꾼 뒤 MD5 앞 8자리
VARIABLE fp_fn NUMBER
DECLARE
  cs VARCHAR2(40); ncs VARCHAR2(40);
BEGIN
  SELECT value INTO cs FROM nls_database_parameters WHERE parameter = 'NLS_CHARACTERSET';
  SELECT value INTO ncs FROM nls_database_parameters WHERE parameter = 'NLS_NCHAR_CHARACTERSET';
  :fp_fn := CASE WHEN DBMS_DB_VERSION.VERSION >= 12 AND cs = 'AL32UTF8' THEN 0 ELSE 1 END;
  IF :fp_fn = 1 THEN
    BEGIN
      EXECUTE IMMEDIATE 'GRANT EXECUTE ON SYS.DBMS_CRYPTO TO PGMIG_FP';
    EXCEPTION WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('  실패: DBMS_CRYPTO 권한 없음. SYSDBA 로 GRANT EXECUTE ON SYS.DBMS_CRYPTO TO SYSTEM WITH GRANT OPTION 후 다시 (' || SQLERRM || ')');
      RAISE;
    END;
    EXECUTE IMMEDIATE 'CREATE OR REPLACE FUNCTION PGMIG_FP.H8_R(x RAW) RETURN NUMBER DETERMINISTIC AS BEGIN IF x IS NULL THEN RETURN NULL; END IF; RETURN TO_NUMBER(SUBSTR(RAWTOHEX(SYS.DBMS_CRYPTO.HASH(x, 2)), 1, 8), ''XXXXXXXX''); END;';
    EXECUTE IMMEDIATE 'CREATE OR REPLACE FUNCTION PGMIG_FP.H8_C(x VARCHAR2) RETURN NUMBER DETERMINISTIC AS BEGIN IF x IS NULL THEN RETURN NULL; END IF; RETURN PGMIG_FP.H8_R(UTL_I18N.STRING_TO_RAW(x, ''AL32UTF8'')); END;';
    -- UTL_I18N.STRING_TO_RAW 는 NVARCHAR2 를 넘겨도 DB 문자셋을 거쳐서 거기 없는 글자를 잃음 (11g KO16MSWIN949 에서 확인)
    -- -> 저장된 바이트를 그대로 꺼내 변환
    EXECUTE IMMEDIATE 'CREATE OR REPLACE FUNCTION PGMIG_FP.H8_N(x NVARCHAR2) RETURN NUMBER DETERMINISTIC AS BEGIN IF x IS NULL THEN RETURN NULL; END IF; RETURN PGMIG_FP.H8_R(UTL_RAW.CONVERT(UTL_RAW.CAST_TO_RAW(x), ''AMERICAN_AMERICA.AL32UTF8'', ''AMERICAN_AMERICA.' || ncs || ''')); END;';
  END IF;
  DBMS_OUTPUT.PUT_LINE('  문자셋 ' || cs || ', 해시 ' || CASE :fp_fn WHEN 0 THEN 'STANDARD_HASH' ELSE 'PGMIG_FP.H8_* (UTF-8 변환)' END);
END;
/

PROMPT == 지문 계산 (테이블마다 1번 스캔)
DECLARE
  fn CONSTANT PLS_INTEGER := :fp_fn;
  -- STANDARD_HASH(NULL) 은 NULL 이 아니라 빈 값의 해시(d41d8cd9...)를 돌려줌 -> NULL 은 합계에서 빼야 PG 쪽과 같음
  h8x CONSTANT VARCHAR2(200) := 'CASE WHEN {X} IS NOT NULL THEN TO_NUMBER(SUBSTR(RAWTOHEX(STANDARD_HASH({X}, ''MD5'')), 1, 8), ''XXXXXXXX'') END';
  TYPE t_vc IS TABLE OF VARCHAR2(4000) INDEX BY PLS_INTEGER;
  e_col t_vc; e_met t_vc; e_sql t_vc;
  k PLS_INTEGER;
  stmt CLOB; cur INTEGER; rc INTEGER; v VARCHAR2(4000); t0 NUMBER;
  -- 블록 안에서 만든 함수(pgname)와 SQLERRM 은 SQL 문 안에서 못 쓰므로 변수에 담아서 INSERT
  v_tab VARCHAR2(128); v_col VARCHAR2(128); v_met VARCHAR2(10); v_err VARCHAR2(400); v_sec NUMBER;

  FUNCTION pgname(n VARCHAR2) RETURN VARCHAR2 IS
  BEGIN RETURN CASE WHEN n = UPPER(n) THEN LOWER(n) ELSE n END; END;
  -- kind: C = VARCHAR2 계열 / N = NVARCHAR2 계열 / R = RAW, BLOB
  FUNCTION h8(x VARCHAR2, kind VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    IF fn = 1 THEN RETURN 'PGMIG_FP.H8_' || kind || '(' || x || ')'; END IF;
    RETURN REPLACE(h8x, '{X}', CASE kind WHEN 'N' THEN 'TO_CHAR(' || x || ')' ELSE x END);   -- 컬럼 이름에 # 가 올 수 있어 {X} 사용
  END;
  PROCEDURE add_m(c VARCHAR2, m VARCHAR2, x VARCHAR2) IS
  BEGIN k := k + 1; e_col(k) := c; e_met(k) := m; e_sql(k) := x; END;
BEGIN
  FOR t IN (SELECT owner, table_name FROM dba_tables
             WHERE owner IN (&&FP_OWNERS) AND temporary = 'N' AND nested = 'NO'
               AND (iot_type IS NULL OR iot_type = 'IOT') AND secondary = 'N'
               AND table_name NOT LIKE 'BIN$%'
             ORDER BY owner, table_name) LOOP
    v_tab := pgname(t.table_name);
    k := 0; e_col.DELETE; e_met.DELETE; e_sql.DELETE;
    add_m(NULL, 'rows', 'COUNT(*)');
    FOR c IN (SELECT column_name, data_type FROM dba_tab_columns
               WHERE owner = t.owner AND table_name = t.table_name ORDER BY column_id) LOOP
      DECLARE
        q  VARCHAR2(200) := '"' || c.column_name || '"';
        dt VARCHAR2(128) := c.data_type;
        ts VARCHAR2(400);
        nk VARCHAR2(1) := CASE WHEN c.data_type IN ('NVARCHAR2', 'NCHAR', 'NCLOB') THEN 'N' ELSE 'C' END;
      BEGIN
        IF dt NOT IN ('LONG', 'LONG RAW') THEN
        add_m(c.column_name, 'nn', 'NVL(SUM(CASE WHEN ' || q || ' IS NOT NULL THEN 1 ELSE 0 END), 0)');
        IF dt IN ('NUMBER', 'FLOAT', 'INTEGER') THEN
          add_m(c.column_name, 'sum', 'SUM(' || q || ')');
          add_m(c.column_name, 'min', 'MIN(' || q || ')');
          add_m(c.column_name, 'max', 'MAX(' || q || ')');
        ELSIF dt IN ('BINARY_FLOAT', 'BINARY_DOUBLE') THEN
          add_m(c.column_name, 'nan',  'NVL(SUM(CASE WHEN ' || q || ' IS NAN THEN 1 ELSE 0 END), 0)');
          add_m(c.column_name, 'inf',  'NVL(SUM(CASE WHEN ' || q || ' IS INFINITE THEN 1 ELSE 0 END), 0)');
          add_m(c.column_name, 'fmin', 'MIN(CASE WHEN ' || q || ' IS NAN OR ' || q || ' IS INFINITE THEN NULL ELSE ' || q || ' END)');
          add_m(c.column_name, 'fmax', 'MAX(CASE WHEN ' || q || ' IS NAN OR ' || q || ' IS INFINITE THEN NULL ELSE ' || q || ' END)');
        ELSIF dt IN ('VARCHAR2', 'NVARCHAR2', 'VARCHAR') THEN
          add_m(c.column_name, 'len',  'SUM(LENGTH4(' || q || '))');
          add_m(c.column_name, 'hash', 'SUM(' || h8(q, nk) || ')');
        ELSIF dt IN ('CHAR', 'NCHAR') THEN
          add_m(c.column_name, 'clen',  'SUM(LENGTH4(RTRIM(' || q || ')))');
          add_m(c.column_name, 'chash', 'SUM(' || h8('RTRIM(' || q || ')', nk) || ')');
        ELSIF dt IN ('CLOB', 'NCLOB') THEN
          add_m(c.column_name, 'llen',  'SUM(DBMS_LOB.GETLENGTH(' || q || '))');
          add_m(c.column_name, 'lhead', 'SUM(' || h8('DBMS_LOB.SUBSTR(' || q || ', 1000, 1)', nk) || ')');
          add_m(c.column_name, 'ltail', 'SUM(' || h8('DBMS_LOB.SUBSTR(' || q || ', 1000, GREATEST(DBMS_LOB.GETLENGTH(' || q || ') - 999, 1))', nk) || ')');
        ELSIF dt = 'BLOB' THEN
          add_m(c.column_name, 'blen',  'SUM(DBMS_LOB.GETLENGTH(' || q || '))');
          add_m(c.column_name, 'bhead', 'SUM(' || h8('DBMS_LOB.SUBSTR(' || q || ', 2000, 1)', 'R') || ')');
        ELSIF dt = 'RAW' THEN
          add_m(c.column_name, 'blen',  'SUM(UTL_RAW.LENGTH(' || q || '))');
          add_m(c.column_name, 'bhash', 'SUM(' || h8(q, 'R') || ')');
        ELSIF dt = 'DATE' OR (dt LIKE 'TIMESTAMP%' AND dt NOT LIKE '%TIME ZONE') THEN
          ts := 'CAST(' || q || ' AS TIMESTAMP(9))';
          add_m(c.column_name, 'ymd', 'SUM(EXTRACT(YEAR FROM ' || ts || ') * 10000 + EXTRACT(MONTH FROM ' || ts || ') * 100 + EXTRACT(DAY FROM ' || ts || '))');
          add_m(c.column_name, 'sod', 'SUM(EXTRACT(HOUR FROM ' || ts || ') * 3600 + EXTRACT(MINUTE FROM ' || ts || ') * 60 + EXTRACT(SECOND FROM ' || ts || '))');
        ELSIF dt LIKE 'TIMESTAMP%TIME ZONE' THEN
          ts := 'SYS_EXTRACT_UTC(CAST(' || q || ' AS TIMESTAMP(9) WITH TIME ZONE))';
          add_m(c.column_name, 'uymd', 'SUM(EXTRACT(YEAR FROM ' || ts || ') * 10000 + EXTRACT(MONTH FROM ' || ts || ') * 100 + EXTRACT(DAY FROM ' || ts || '))');
          add_m(c.column_name, 'usod', 'SUM(EXTRACT(HOUR FROM ' || ts || ') * 3600 + EXTRACT(MINUTE FROM ' || ts || ') * 60 + EXTRACT(SECOND FROM ' || ts || '))');
        ELSIF dt LIKE 'INTERVAL YEAR%' THEN
          add_m(c.column_name, 'imon', 'SUM(EXTRACT(YEAR FROM ' || q || ') * 12 + EXTRACT(MONTH FROM ' || q || '))');
        ELSIF dt LIKE 'INTERVAL DAY%' THEN
          add_m(c.column_name, 'isec', 'SUM(EXTRACT(DAY FROM ' || q || ') * 86400 + EXTRACT(HOUR FROM ' || q || ') * 3600 + EXTRACT(MINUTE FROM ' || q || ') * 60 + EXTRACT(SECOND FROM ' || q || '))');
        END IF;
        END IF;   -- LONG 제외
      END;
    END LOOP;

    -- 한 번의 SELECT 로 모든 지표 (DBMS_SQL: 컬럼 수 제한 없이 / 4000자 넘는 SQL 도 CLOB 로)
    DBMS_LOB.CREATETEMPORARY(stmt, TRUE);
    DBMS_LOB.APPEND(stmt, 'SELECT ');
    FOR i IN 1 .. k LOOP
      IF i > 1 THEN DBMS_LOB.APPEND(stmt, ', '); END IF;
      IF e_met(i) IN ('fmin', 'fmax') THEN
        DBMS_LOB.APPEND(stmt, 'TO_CHAR(' || e_sql(i) || ')');
      ELSE
        DBMS_LOB.APPEND(stmt, 'TO_CHAR(' || e_sql(i) || ', ''TM9'')');
      END IF;
    END LOOP;
    DBMS_LOB.APPEND(stmt, ' FROM "' || t.owner || '"."' || t.table_name || '"');
    t0 := DBMS_UTILITY.GET_TIME;
    BEGIN
      cur := DBMS_SQL.OPEN_CURSOR;
      DBMS_SQL.PARSE(cur, stmt, DBMS_SQL.NATIVE);
      FOR i IN 1 .. k LOOP DBMS_SQL.DEFINE_COLUMN(cur, i, v, 400); END LOOP;
      rc := DBMS_SQL.EXECUTE_AND_FETCH(cur);
      FOR i IN 1 .. k LOOP
        DBMS_SQL.COLUMN_VALUE(cur, i, v);
        v_col := CASE WHEN e_col(i) IS NOT NULL THEN pgname(e_col(i)) END;
        v_met := e_met(i);
        v_sec := (DBMS_UTILITY.GET_TIME - t0) / 100;
        INSERT INTO PGMIG_FP.FP (OWNER, TAB, COL, METRIC, VAL, SECS) VALUES (t.owner, v_tab, v_col, v_met, v, v_sec);
      END LOOP;
      DBMS_SQL.CLOSE_CURSOR(cur);
      DBMS_OUTPUT.PUT_LINE('  ' || RPAD(t.owner || '.' || t.table_name, 40) || LPAD(k, 4) || ' 지표  '
                           || TO_CHAR((DBMS_UTILITY.GET_TIME - t0) / 100, 'FM9990.00') || '초');
    EXCEPTION WHEN OTHERS THEN
      v_err := SUBSTR(SQLERRM, 1, 130);
      IF DBMS_SQL.IS_OPEN(cur) THEN DBMS_SQL.CLOSE_CURSOR(cur); END IF;
      INSERT INTO PGMIG_FP.FP (OWNER, TAB, COL, METRIC, VAL) VALUES (t.owner, v_tab, NULL, 'error', v_err);
      DBMS_OUTPUT.PUT_LINE('  ' || RPAD(t.owner || '.' || t.table_name, 40) || ' 실패: ' || v_err);
    END;
    DBMS_LOB.FREETEMPORARY(stmt);
    COMMIT;
  END LOOP;
END;
/

PROMPT == 객체 수 (PG 쪽 bench_fp.objects() 와 비교)
SET FEEDBACK OFF
INSERT INTO PGMIG_FP.FP (OWNER, TAB, COL, METRIC, VAL)
SELECT owner, '#objects', LOWER(k), 'count', TO_CHAR(n) FROM (
  SELECT owner, 'table' k, COUNT(*) n FROM dba_tables WHERE owner IN (&&FP_OWNERS) AND temporary = 'N' AND nested = 'NO' AND secondary = 'N' GROUP BY owner
  UNION ALL SELECT owner, 'column', COUNT(*) FROM dba_tab_columns c WHERE owner IN (&&FP_OWNERS)
     AND table_name IN (SELECT table_name FROM dba_tables t WHERE t.owner = c.owner) GROUP BY owner
  UNION ALL SELECT owner, 'pk',     COUNT(*) FROM dba_constraints WHERE owner IN (&&FP_OWNERS) AND constraint_type = 'P' AND table_name NOT LIKE 'BIN$%' GROUP BY owner
  UNION ALL SELECT owner, 'unique', COUNT(*) FROM dba_constraints WHERE owner IN (&&FP_OWNERS) AND constraint_type = 'U' GROUP BY owner
  UNION ALL SELECT owner, 'fk',     COUNT(*) FROM dba_constraints WHERE owner IN (&&FP_OWNERS) AND constraint_type = 'R' GROUP BY owner
  UNION ALL SELECT owner, 'check',  COUNT(*) FROM dba_constraints WHERE owner IN (&&FP_OWNERS) AND constraint_type = 'C'
     AND generated = 'USER NAME' GROUP BY owner                           -- NOT NULL 자동 제약 제외
  UNION ALL SELECT owner, 'index',  COUNT(*) FROM dba_indexes i WHERE owner IN (&&FP_OWNERS) AND index_type <> 'LOB'
     AND NOT EXISTS (SELECT 1 FROM dba_constraints k WHERE k.owner = i.owner AND k.index_name = i.index_name AND k.constraint_type IN ('P', 'U'))
     GROUP BY owner                                                       -- PK/UK 가 만든 인덱스 제외
  UNION ALL SELECT sequence_owner, 'sequence', COUNT(*) FROM dba_sequences WHERE sequence_owner IN (&&FP_OWNERS)
     AND sequence_name NOT LIKE 'ISEQ$$%' GROUP BY sequence_owner
  UNION ALL SELECT table_owner, 'partition', COUNT(*) FROM dba_tab_partitions WHERE table_owner IN (&&FP_OWNERS) GROUP BY table_owner
  UNION ALL SELECT owner, LOWER(object_type), COUNT(*) FROM dba_objects WHERE owner IN (&&FP_OWNERS)
     AND object_type IN ('VIEW', 'FUNCTION', 'PROCEDURE', 'PACKAGE', 'TRIGGER') GROUP BY owner, object_type
);
-- identity 뷰는 12c 부터
BEGIN
  IF DBMS_DB_VERSION.VERSION >= 12 THEN
    EXECUTE IMMEDIATE q'[INSERT INTO PGMIG_FP.FP (OWNER, TAB, COL, METRIC, VAL)
      SELECT owner, '#objects', 'identity', 'count', TO_CHAR(COUNT(*)) FROM dba_tab_identity_cols WHERE owner IN (&&FP_OWNERS) GROUP BY owner]';
  END IF;
END;
/
-- 시퀀스 다음 값 (identity 내부 시퀀스 제외)
INSERT INTO PGMIG_FP.FP (OWNER, TAB, COL, METRIC, VAL)
SELECT sequence_owner, '#sequences', LOWER(sequence_name), 'last', TO_CHAR(last_number)
  FROM dba_sequences WHERE sequence_owner IN (&&FP_OWNERS) AND sequence_name NOT LIKE 'ISEQ$$%';
COMMIT;

PROMPT == CSV 저장: bench_fp_oracle.csv
-- SET MARKUP CSV 는 12.2 의 sqlplus 부터라 직접 만듦 (11g 서버의 sqlplus 로도 되게)
SET TERMOUT OFF
SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 4000
SET TRIMSPOOL ON
SPOOL bench_fp_oracle.csv
PROMPT "OWNER","TAB","COL","METRIC","VAL"
SELECT '"' || owner || '","' || REPLACE(tab, '"', '""') || '","' || REPLACE(col, '"', '""') || '","' || metric || '","' || REPLACE(val, '"', '""') || '"'
  FROM PGMIG_FP.FP ORDER BY owner, tab, col NULLS FIRST, metric;
SPOOL OFF
SET HEADING ON
SET LINESIZE 200
SET TERMOUT ON
SET PAGESIZE 50
SET FEEDBACK ON
SELECT COUNT(*) metrics, COUNT(DISTINCT tab) tabs, SUM(CASE WHEN metric = 'error' THEN 1 ELSE 0 END) errors FROM PGMIG_FP.FP;
PROMPT 완료. bench_fp_oracle.csv 를 PG 서버로 복사 -> bench/ORACLE_BENCH_GUIDE.txt 의 "정확도 비교"
