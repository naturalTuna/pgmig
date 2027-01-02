-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
-- =====================================================================
-- 이관 결과 채점기 (툴과 무관)  — test/oracle/06_bench_fingerprint.sql 의 짝
--   오라클에서 직접 계산한 컬럼별 지문(bench_fp_oracle.csv)과
--   이관된 PG 테이블에서 같은 방식으로 계산한 값을 비교한다.
--   pgmover / ora2pg / ora_migrator 등이 각각 옮긴 DB(또는 스키마)마다 실행.
--
--   설치 (채점할 DB 마다 한 번):  psql -d <DB> -f bench/fingerprint_pg.sql
--   지문 불러오기:               psql -d <DB> -c "\copy bench_fp.ora FROM 'bench_fp_oracle.csv' CSV HEADER"
--   채점:
--     SELECT * FROM bench_fp.summary('<이관된 스키마>');                       -- 상태별 개수
--     SELECT * FROM bench_fp.compare('<스키마>') WHERE status NOT IN ('OK');    -- 틀린 것만
--     SELECT * FROM bench_fp.compare_objects('<스키마>');                      -- 객체 수 (PK/FK/인덱스/뷰 ...)
--     SELECT * FROM bench_fp.compare_sequences('<스키마>');                    -- 시퀀스 다음 값
--     SELECT * FROM bench_fp.types('<스키마>');                                -- 컬럼 타입 (툴끼리 diff 용)
--   지우기: DROP SCHEMA bench_fp CASCADE;
--
--   상태
--     OK          일치
--     NEAR        부동소수 / 38자리 넘는 합의 표현 오차 (사실상 일치)
--     ROUNDED     초 단위 합이 행당 0.5µs 이내로 다름 = TIMESTAMP(9)/INTERVAL(9) -> 마이크로초 반올림
--     DIFF        값이 다름 (이관 오류 또는 타입 손실)
--     MISSING_TAB / MISSING_COL   이관 안 됨 (툴이 제외했거나 이름이 바뀜)
--     ERROR       PG 에서 계산 실패 (예: BLOB 을 oid(large object)로 옮겨서 bytea 함수가 안 됨)
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS bench_fp;
CREATE TABLE IF NOT EXISTS bench_fp.ora (owner text, tab text, col text, metric text, val text);
-- SQL*Plus CSV 는 NULL 을 "" 로 쓸 수 있고 \copy 는 그걸 빈 문자열로 읽음 -> NULL 로 통일 (오라클은 원래 둘이 같음)
CREATE OR REPLACE FUNCTION bench_fp.ora_null() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN NEW.col := NULLIF(NEW.col, ''); NEW.val := NULLIF(NEW.val, ''); RETURN NEW; END $$;
DROP TRIGGER IF EXISTS ora_null ON bench_fp.ora;
CREATE TRIGGER ora_null BEFORE INSERT ON bench_fp.ora FOR EACH ROW EXECUTE FUNCTION bench_fp.ora_null();

CREATE OR REPLACE FUNCTION bench_fp.h8(text) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT AS
$$ SELECT ('x' || substr(md5($1), 1, 8))::bit(32)::bigint $$;
CREATE OR REPLACE FUNCTION bench_fp.h8(bytea) RETURNS bigint LANGUAGE sql IMMUTABLE STRICT AS
$$ SELECT ('x' || substr(md5($1), 1, 8))::bit(32)::bigint $$;

-- 지표 하나의 PG 쪽 계산식 (c = 따옴표 친 컬럼, typ = 그 컬럼의 PG 타입)
CREATE OR REPLACE FUNCTION bench_fp.expr(c text, metric text, typ text) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  t  text := CASE WHEN typ = 'timestamp with time zone' THEN format('(%s AT TIME ZONE ''UTC'')', c) ELSE c END;
  fx text := format('%s::text NOT IN (''NaN'', ''Infinity'', ''-Infinity'')', c);
BEGIN
  RETURN CASE metric
    WHEN 'rows'  THEN 'count(*)'
    WHEN 'nn'    THEN format('count(%s)', c)
    WHEN 'sum'   THEN format('sum(%s::numeric)', c)
    WHEN 'min'   THEN format('min(%s::numeric)', c)
    WHEN 'max'   THEN format('max(%s::numeric)', c)
    WHEN 'nan'   THEN format('count(*) FILTER (WHERE %s::text = ''NaN'')', c)
    WHEN 'inf'   THEN format('count(*) FILTER (WHERE %s::text IN (''Infinity'', ''-Infinity''))', c)
    WHEN 'fmin'  THEN format('min(%s::float8) FILTER (WHERE %s)', c, fx)
    WHEN 'fmax'  THEN format('max(%s::float8) FILTER (WHERE %s)', c, fx)
    WHEN 'len'   THEN format('sum(length(%s::text))', c)
    WHEN 'hash'  THEN format('sum(bench_fp.h8(%s::text))', c)
    WHEN 'clen'  THEN format('sum(length(NULLIF(rtrim(%s::text), '''')))', c)
    WHEN 'chash' THEN format('sum(bench_fp.h8(NULLIF(rtrim(%s::text), '''')))', c)
    WHEN 'llen'  THEN format('sum(length(%s::text))', c)
    WHEN 'lhead' THEN format('sum(bench_fp.h8(NULLIF(left(%s::text, 1000), '''')))', c)
    WHEN 'ltail' THEN format('sum(bench_fp.h8(NULLIF(right(%s::text, 1000), '''')))', c)
    WHEN 'blen'  THEN format('sum(octet_length(%s))', c)
    WHEN 'bhead' THEN format('sum(bench_fp.h8(NULLIF(substring(%s FROM 1 FOR 2000), ''''::bytea)))', c)
    WHEN 'bhash' THEN format('sum(bench_fp.h8(%s::bytea))', c)
    WHEN 'ymd'   THEN format('sum(extract(year FROM %1$s) * 10000 + extract(month FROM %1$s) * 100 + extract(day FROM %1$s))', c)
    WHEN 'sod'   THEN format('sum(extract(hour FROM %1$s) * 3600 + extract(minute FROM %1$s) * 60 + extract(second FROM %1$s))', c)
    WHEN 'uymd'  THEN format('sum(extract(year FROM %1$s) * 10000 + extract(month FROM %1$s) * 100 + extract(day FROM %1$s))', t)
    WHEN 'usod'  THEN format('sum(extract(hour FROM %1$s) * 3600 + extract(minute FROM %1$s) * 60 + extract(second FROM %1$s))', t)
    WHEN 'imon'  THEN format('sum(extract(year FROM %1$s) * 12 + extract(month FROM %1$s))', c)
    WHEN 'isec'  THEN format('sum(extract(day FROM %1$s) * 86400 + extract(hour FROM %1$s) * 3600 + extract(minute FROM %1$s) * 60 + extract(second FROM %1$s))', c)
  END;
END $$;

-- 두 값 판정
CREATE OR REPLACE FUNCTION bench_fp.judge(metric text, o text, p text, nn numeric) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE a numeric; b numeric; fa float8; fb float8;
BEGIN
  IF o IS NULL AND p IS NULL THEN RETURN 'OK'; END IF;
  IF o IS NULL OR p IS NULL THEN RETURN 'DIFF'; END IF;
  IF metric IN ('fmin', 'fmax') THEN
    fa := o::float8; fb := p::float8;
    IF fa = fb THEN RETURN 'OK'; END IF;
    RETURN CASE WHEN abs(fa - fb) <= 1e-6 * greatest(abs(fa), abs(fb)) THEN 'NEAR' ELSE 'DIFF' END;
  END IF;
  a := o::numeric; b := p::numeric;
  IF a = b THEN RETURN 'OK'; END IF;
  IF metric IN ('sod', 'usod', 'isec') AND abs(a - b) <= 0.0000005 * greatest(coalesce(nn, 1), 1) + 1e-9 THEN
    RETURN 'ROUNDED';
  END IF;
  IF metric IN ('sum', 'min', 'max') AND abs(a - b) <= 1e-30 * greatest(abs(a), abs(b)) THEN
    RETURN 'NEAR';
  END IF;
  RETURN 'DIFF';
EXCEPTION WHEN others THEN
  RETURN CASE WHEN o = p THEN 'OK' ELSE 'DIFF' END;
END $$;

-- 채점: 테이블마다 한 번 스캔
CREATE OR REPLACE FUNCTION bench_fp.compare(p_schema text, p_owner text DEFAULT NULL)
RETURNS TABLE (tab text, col text, metric text, ora text, pg text, status text, note text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
  t record; r record; exprs text[]; keys int[]; res text[]; i int; e text; nn numeric; one text;
BEGIN
  PERFORM set_config('client_min_messages', 'warning', true);
  CREATE TEMP TABLE IF NOT EXISTS _fp_rows (n int, col text, metric text, val text, typ text);
  FOR t IN SELECT DISTINCT o.tab FROM bench_fp.ora o
            WHERE o.tab NOT LIKE '#%' AND (p_owner IS NULL OR o.owner = p_owner) ORDER BY 1 LOOP
    IF to_regclass(format('%I.%I', p_schema, t.tab)) IS NULL THEN
      RETURN QUERY SELECT t.tab, o.col, o.metric, o.val, NULL::text, 'MISSING_TAB', NULL::text
                     FROM bench_fp.ora o WHERE o.tab = t.tab AND (p_owner IS NULL OR o.owner = p_owner);
      CONTINUE;
    END IF;
    exprs := '{}'; keys := '{}';
    -- 지표 목록 (번호를 붙여 결과 배열과 맞춤)
    TRUNCATE _fp_rows;
    INSERT INTO _fp_rows
    SELECT row_number() OVER (), o.col, o.metric, o.val,
           (SELECT format_type(a.atttypid, a.atttypmod) FROM pg_attribute a
             WHERE a.attrelid = format('%I.%I', p_schema, t.tab)::regclass AND a.attname = o.col::name   -- ::name = 63byte 로 자름 (긴 이름)
               AND a.attnum > 0 AND NOT a.attisdropped)
      FROM bench_fp.ora o WHERE o.tab = t.tab AND (p_owner IS NULL OR o.owner = p_owner);
    FOR r IN SELECT * FROM _fp_rows ORDER BY n LOOP
      IF r.metric = 'error' THEN CONTINUE; END IF;
      IF r.col IS NOT NULL AND r.typ IS NULL THEN CONTINUE; END IF;
      e := bench_fp.expr(CASE WHEN r.col IS NULL THEN NULL ELSE quote_ident(r.col) END, r.metric,
                         regexp_replace(coalesce(r.typ, ''), '\(.*\)', ''));
      IF e IS NULL THEN CONTINUE; END IF;
      exprs := exprs || format('(%s)::text', e);
      keys  := keys || r.n;
    END LOOP;
    res := NULL;
    IF array_length(exprs, 1) > 0 THEN
      BEGIN
        EXECUTE format('SELECT ARRAY[%s] FROM %I.%I', array_to_string(exprs, ', '), p_schema, t.tab) INTO res;
      EXCEPTION WHEN others THEN
        -- 한 번에 안 되면 지표마다 따로 (어느 컬럼이 문제인지 표시)
        res := array_fill(NULL::text, ARRAY[array_length(exprs, 1)]);
        FOR i IN 1 .. array_length(exprs, 1) LOOP
          BEGIN
            EXECUTE format('SELECT %s FROM %I.%I', exprs[i], p_schema, t.tab) INTO STRICT one;
            res[i] := one;
          EXCEPTION WHEN others THEN
            res[i] := '#ERROR ' || SQLERRM;
          END;
        END LOOP;
      END;
    END IF;
    FOR r IN SELECT * FROM _fp_rows ORDER BY n LOOP
      tab := t.tab; col := r.col; metric := r.metric; ora := r.val; pg := NULL; note := r.typ;
      IF r.metric = 'error' THEN
        status := 'SKIP'; note := '오라클 쪽 지문 실패: ' || r.val;
      ELSIF r.col IS NOT NULL AND r.typ IS NULL THEN
        status := 'MISSING_COL';
      ELSE
        i := array_position(keys, r.n);
        IF i IS NULL THEN
          status := 'SKIP'; note := '지원 안 하는 지표';
        ELSE
          pg := res[i];
          IF pg LIKE '#ERROR %' THEN
            status := 'ERROR'; note := r.typ || ' : ' || substr(pg, 8); pg := NULL;
          ELSE
            SELECT o.val::numeric INTO nn FROM _fp_rows o WHERE o.col IS NOT DISTINCT FROM r.col AND o.metric = 'nn';
            status := bench_fp.judge(r.metric, r.val, pg, nn);
          END IF;
        END IF;
      END IF;
      RETURN NEXT;
    END LOOP;
  END LOOP;
END $$;

-- 상태별 개수 + 테이블별 요약
CREATE OR REPLACE FUNCTION bench_fp.summary(p_schema text, p_owner text DEFAULT NULL)
RETURNS TABLE (tab text, ok bigint, near bigint, rounded bigint, diff bigint, missing bigint, error bigint, bad_cols text)
LANGUAGE sql AS $$
  WITH c AS (SELECT * FROM bench_fp.compare(p_schema, p_owner))
  SELECT coalesce(tab, '== 합계'),
         count(*) FILTER (WHERE status = 'OK'), count(*) FILTER (WHERE status = 'NEAR'),
         count(*) FILTER (WHERE status = 'ROUNDED'), count(*) FILTER (WHERE status = 'DIFF'),
         count(*) FILTER (WHERE status LIKE 'MISSING%'), count(*) FILTER (WHERE status = 'ERROR'),
         string_agg(DISTINCT coalesce(col, '(rows)') || ':' || metric, ' ') FILTER (WHERE status IN ('DIFF', 'MISSING_COL', 'ERROR'))
    FROM c GROUP BY ROLLUP (tab) ORDER BY tab IS NULL, tab
$$;

-- PG 쪽 객체 수 (06 의 #objects 와 같은 기준)
CREATE OR REPLACE FUNCTION bench_fp.objects(p_schema text) RETURNS TABLE (kind text, n bigint) LANGUAGE sql AS $$
  WITH ns AS (SELECT oid FROM pg_namespace WHERE nspname = p_schema),
  rel AS (SELECT c.* FROM pg_class c JOIN ns ON c.relnamespace = ns.oid)
  SELECT 'table', count(*) FROM rel WHERE relkind IN ('r', 'p') AND NOT relispartition
  UNION ALL SELECT 'column', count(*) FROM pg_attribute a JOIN rel ON a.attrelid = rel.oid
     WHERE rel.relkind IN ('r', 'p') AND NOT rel.relispartition AND a.attnum > 0 AND NOT a.attisdropped
  UNION ALL SELECT 'pk',     count(*) FROM pg_constraint k JOIN rel ON k.conrelid = rel.oid WHERE k.contype = 'p' AND NOT rel.relispartition
  UNION ALL SELECT 'unique', count(*) FROM pg_constraint k JOIN rel ON k.conrelid = rel.oid WHERE k.contype = 'u' AND NOT rel.relispartition
  UNION ALL SELECT 'fk',     count(*) FROM pg_constraint k JOIN rel ON k.conrelid = rel.oid WHERE k.contype = 'f' AND NOT rel.relispartition
  UNION ALL SELECT 'check',  count(*) FROM pg_constraint k JOIN rel ON k.conrelid = rel.oid WHERE k.contype = 'c' AND NOT rel.relispartition
  UNION ALL SELECT 'index',  count(*) FROM pg_index i JOIN rel ON i.indrelid = rel.oid
     WHERE NOT rel.relispartition AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid AND k.contype IN ('p', 'u'))
  UNION ALL SELECT 'sequence', count(*) FROM rel WHERE relkind = 'S'
     AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = rel.oid AND d.deptype = 'i')       -- identity 내부 시퀀스 제외
  UNION ALL SELECT 'identity', count(*) FROM pg_attribute a JOIN rel ON a.attrelid = rel.oid
     WHERE a.attidentity <> '' AND NOT rel.relispartition
  UNION ALL SELECT 'partition', count(*) FROM rel WHERE relispartition AND relkind IN ('r', 'p')
  UNION ALL SELECT 'view', count(*) FROM rel WHERE relkind IN ('v', 'm')
  UNION ALL SELECT 'function',  count(*) FROM pg_proc p JOIN ns ON p.pronamespace = ns.oid WHERE p.prokind = 'f'
  UNION ALL SELECT 'procedure', count(*) FROM pg_proc p JOIN ns ON p.pronamespace = ns.oid WHERE p.prokind = 'p'
  UNION ALL SELECT 'trigger', count(*) FROM pg_trigger g JOIN rel ON g.tgrelid = rel.oid WHERE NOT g.tgisinternal
$$;

CREATE OR REPLACE FUNCTION bench_fp.compare_objects(p_schema text, p_owner text DEFAULT NULL)
RETURNS TABLE (kind text, oracle bigint, pg bigint, status text) LANGUAGE sql AS $$
  SELECT coalesce(o.col, p.kind), o.n, p.n,
         CASE WHEN o.n IS NOT DISTINCT FROM p.n THEN 'OK'
              WHEN o.col = 'package' THEN 'PG 에 없음 (함수로 풀어야 함)'
              WHEN coalesce(p.n, 0) < coalesce(o.n, 0) THEN 'PG 가 적음'
              ELSE 'PG 가 많음' END
    FROM (SELECT col, sum(val::bigint) n FROM bench_fp.ora WHERE tab = '#objects' AND (p_owner IS NULL OR owner = p_owner) GROUP BY col) o
    FULL JOIN bench_fp.objects(p_schema) p ON p.kind = o.col
   ORDER BY 1
$$;

-- 시퀀스: PG 의 다음 값이 오라클 LAST_NUMBER(캐시 포함 상한) 이상이면 키 충돌 없음
CREATE OR REPLACE FUNCTION bench_fp.compare_sequences(p_schema text)
RETURNS TABLE (seq text, oracle_last_number numeric, pg_next numeric, status text) LANGUAGE plpgsql AS $$
DECLARE r record; v numeric; called boolean; inc numeric;
BEGIN
  FOR r IN SELECT o.col, o.val::numeric val FROM bench_fp.ora o WHERE o.tab = '#sequences' ORDER BY 1 LOOP
    seq := r.col; oracle_last_number := r.val; pg_next := NULL;
    IF to_regclass(format('%I.%I', p_schema, r.col)) IS NULL THEN
      status := 'MISSING';
    ELSE
      EXECUTE format('SELECT last_value, is_called FROM %I.%I', p_schema, r.col) INTO v, called;
      SELECT s.seqincrement INTO inc FROM pg_sequence s WHERE s.seqrelid = format('%I.%I', p_schema, r.col)::regclass;
      pg_next := CASE WHEN called THEN v + inc ELSE v END;
      status := CASE WHEN pg_next >= r.val THEN 'OK' ELSE 'LOW (키 충돌 위험)' END;
    END IF;
    RETURN NEXT;
  END LOOP;
END $$;

-- 컬럼 타입 (툴마다 뽑아서 diff)
CREATE OR REPLACE FUNCTION bench_fp.types(p_schema text) RETURNS TABLE (tab text, col text, pg_type text, not_null boolean)
LANGUAGE sql AS $$
  SELECT c.relname::text, a.attname::text, format_type(a.atttypid, a.atttypmod), a.attnotnull
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = p_schema AND c.relkind IN ('r', 'p') AND NOT c.relispartition AND a.attnum > 0 AND NOT a.attisdropped
   ORDER BY 1, a.attnum
$$;

-- PG -> PG 비교나 테스트용: 임의 스키마의 지문을 bench_fp.ora 형식으로 만든다 (오라클 없이 채점기 점검)
CREATE OR REPLACE FUNCTION bench_fp.fingerprint(p_schema text, p_owner text DEFAULT 'PG')
RETURNS SETOF bench_fp.ora LANGUAGE plpgsql AS $$
DECLARE t record; a record; ms text[]; m text; v text; tp text;
BEGIN
  FOR t IN SELECT c.relname::text tab FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = p_schema AND c.relkind IN ('r', 'p') AND NOT c.relispartition ORDER BY 1 LOOP
    EXECUTE format('SELECT count(*)::text FROM %I.%I', p_schema, t.tab) INTO v;
    RETURN NEXT (p_owner, t.tab, NULL, 'rows', v)::bench_fp.ora;
    FOR a IN SELECT attname::text col, format_type(atttypid, atttypmod) typ FROM pg_attribute
              WHERE attrelid = format('%I.%I', p_schema, t.tab)::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum LOOP
      tp := regexp_replace(a.typ, '\(.*\)', '');
      ms := ARRAY['nn'] || CASE
        WHEN tp IN ('smallint', 'integer', 'bigint', 'numeric') THEN ARRAY['sum', 'min', 'max']
        WHEN tp IN ('real', 'double precision') THEN ARRAY['nan', 'inf', 'fmin', 'fmax']
        WHEN tp IN ('character varying', 'text') THEN ARRAY['len', 'hash']
        WHEN tp = 'character' THEN ARRAY['clen', 'chash']
        WHEN tp = 'bytea' THEN ARRAY['blen', 'bhead']
        WHEN tp IN ('timestamp without time zone', 'date') THEN ARRAY['ymd', 'sod']
        WHEN tp = 'timestamp with time zone' THEN ARRAY['uymd', 'usod']
        WHEN tp = 'interval' THEN ARRAY['imon', 'isec']
        ELSE '{}'::text[] END;
      FOREACH m IN ARRAY ms LOOP
        EXECUTE format('SELECT (%s)::text FROM %I.%I', bench_fp.expr(quote_ident(a.col), m, tp), p_schema, t.tab) INTO v;
        RETURN NEXT (p_owner, t.tab, a.col, m, v)::bench_fp.ora;
      END LOOP;
    END LOOP;
  END LOOP;
END $$;
