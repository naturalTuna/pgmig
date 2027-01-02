-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
-- =====================================================================
-- pgmover 소스 플러그인 : Oracle (oracle_fdw)
--   카탈로그는 foreign table(서브쿼리) 로 읽어서 pgmover.oc_* 로컬 사본을 만든 뒤 정규화
--   ora_dict = all | dba  (dba 는 SELECT ANY DICTIONARY 권한 필요)
--   쿼리를 table 옵션으로 줄 때: oracle_fdw 가 SELECT * FROM (쿼리) 로 감싸 컬럼 이름을 읽으므로
--     이름이 겹치면 ORA-00918, MIN("ID") 처럼 별칭 없는 식이면 이름에 따옴표가 들어가 실패
--     -> 모든 식에 별칭, 이름은 겹치지 않게 (test/lint_oracle_queries.py 가 검사)
--   oracle_fdw 는 foreign table 컬럼을 "순서"로 매칭함 -> stage 테이블은 column_id 순서 그대로 만듦
-- =====================================================================

CREATE FUNCTION pgmover.ora_q(n text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT '"' || n || '"' $$;

-- Oracle -> PostgreSQL 타입. NULL = 미지원
CREATE FUNCTION pgmover.ora_type(t text, clen int, prec int, scale int) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
SELECT CASE
  WHEN t IN ('VARCHAR2', 'NVARCHAR2', 'VARCHAR') THEN format('varchar(%s)', greatest(clen, 1))
  WHEN t IN ('CHAR', 'NCHAR')                    THEN format('char(%s)', greatest(clen, 1))
  WHEN t IN ('CLOB', 'NCLOB', 'LONG')            THEN 'text'
  WHEN t IN ('BLOB', 'RAW', 'LONG RAW', 'BFILE') THEN 'bytea'
  WHEN t = 'NUMBER' THEN
    CASE WHEN prec IS NULL THEN 'numeric'
         WHEN coalesce(scale, 0) = 0 THEN
           CASE WHEN prec < 5  THEN 'smallint'
                WHEN prec < 10 THEN 'integer'
                WHEN prec < 19 THEN 'bigint'
                ELSE format('numeric(%s)', prec) END
         WHEN scale BETWEEN 1 AND prec THEN format('numeric(%s,%s)', prec, scale)
         ELSE 'numeric' END
  WHEN t = 'FLOAT'         THEN 'numeric'            -- 정밀도 손실 없게 numeric
  WHEN t = 'BINARY_FLOAT'  THEN 'real'
  WHEN t = 'BINARY_DOUBLE' THEN 'double precision'
  WHEN t = 'DATE'          THEN 'timestamp(0)'       -- 오라클 DATE 는 시분초 포함
  WHEN t ~ '^TIMESTAMP\(\d\) WITH (LOCAL )?TIME ZONE$'
       THEN format('timestamptz(%s)', least(substring(t FROM '\((\d)\)')::int, 6))
  WHEN t ~ '^TIMESTAMP\(\d\)$'
       THEN format('timestamp(%s)', least(substring(t FROM '\((\d)\)')::int, 6))
  WHEN t ~ '^INTERVAL '    THEN 'interval'
  WHEN t ~ '(^|\.)XMLTYPE$' THEN 'xml'
  ELSE NULL END
$$;

-- 따옴표 밖의 부분에만 정규식 치환 적용 (문자열 리터럴은 건드리지 않음)
CREATE FUNCTION pgmover.ora_outside(s text, pat text, rep text, flags text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  parts text[];
  i int;
BEGIN
  IF s IS NULL THEN RETURN NULL; END IF;
  parts := string_to_array(s, '''');
  FOR i IN 1 .. coalesce(array_length(parts, 1), 0) LOOP
    IF i % 2 = 1 THEN parts[i] := regexp_replace(parts[i], pat, rep, flags); END IF;
  END LOOP;
  RETURN array_to_string(parts, '''');
END $$;

-- 정규식 특수문자 이스케이프
CREATE FUNCTION pgmover.re_esc(s text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT regexp_replace(s, '([\\.$^*+?()\[\]{}|#])', '\\\1', 'g') $$;

-- 오라클 식(CHECK, 인덱스 식, default, 뷰) -> PostgreSQL 식 : 안전한 치환만
CREATE FUNCTION pgmover.ora_expr(s text, p_owner text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  r text;
  sch text;
BEGIN
  IF s IS NULL THEN RETURN NULL; END IF;
  -- 소스 스키마 참조 -> target 스키마 ("HR". / HR. 둘 다)
  FOR sch IN SELECT btrim(x) FROM unnest(string_to_array(pgmover.cfg('schemas', ''), ',')) x WHERE btrim(x) <> '' LOOP
    s := pgmover.ora_outside(s, '"' || pgmover.re_esc(sch) || '"\s*\.', quote_ident(pgmover.tgt_schema(sch)) || '.', 'g');
    s := pgmover.ora_outside(s, '(^|[^\w$#"])' || pgmover.re_esc(sch) || '\s*\.', '\1' || quote_ident(pgmover.tgt_schema(sch)) || '.', 'gi');
  END LOOP;
  -- "대문자" 식별자 -> 소문자 (리터럴 안은 제외)
  FOR r IN SELECT DISTINCT m[1] FROM regexp_matches(s, '"([^"]+)"', 'g') AS m LOOP
    s := pgmover.ora_outside(s, '"' || pgmover.re_esc(r) || '"', '"' || pgmover.tgt_name(r) || '"', 'g');
  END LOOP;
  s := pgmover.ora_outside(s, '\msysdate\M', 'LOCALTIMESTAMP(0)', 'gi');
  s := pgmover.ora_outside(s, '\msystimestamp\M', 'CURRENT_TIMESTAMP', 'gi');
  s := pgmover.ora_outside(s, '\mnvl\s*\(', 'coalesce(', 'gi');
  s := pgmover.ora_outside(s, '\mempty_clob\s*\(\s*\)', '''''', 'gi');
  s := pgmover.ora_outside(s, '\mempty_blob\s*\(\s*\)', '''''::bytea', 'gi');
  -- seq.NEXTVAL -> nextval('seq') (스키마 없으면 소유자 스키마를 붙임: default 는 search_path 와 무관하게 동작해야 함)
  s := pgmover.ora_outside(s, '(("?[\w$#]+"?)\s*\.\s*)?("?[\w$#]+"?)\s*\.\s*"?nextval\M"?', 'nextval(''\1\3'')', 'gi');
  s := pgmover.ora_outside(s, '(("?[\w$#]+"?)\s*\.\s*)?("?[\w$#]+"?)\s*\.\s*"?currval\M"?', 'currval(''\1\3'')', 'gi');
  IF p_owner IS NOT NULL THEN
    s := regexp_replace(s, '\m(nextval|currval)\(''("?[\w$#]+"?)''\)',
                        '\1(''' || replace(quote_ident(pgmover.tgt_schema(p_owner)), '\', '\\') || '.\2'')', 'gi');
  END IF;
  RETURN btrim(s);
END $$;

-- =====================================================================
-- 오라클 SQL 식/조회문 -> PostgreSQL (뷰, CHECK, 함수기반 인덱스, default)
--   토큰 배열로 나눠서 바꿈 -> 문자열 리터럴/따옴표 이름/주석 안은 건드리지 않음
--   원칙: 결과가 오라클과 같다고 볼 수 있을 때만 바꾸고, 애매하면 그대로 둬서 생성이 실패하게 함 (리포트에 가이드)
--         바꾼 뷰의 결과는 viewcheck 로 오라클과 비교
--   안 바꾸는 것: MODEL, PL/SQL 함수, 조인과 섞인 CONNECT BY, 타입을 모르는 컬럼의 날짜 연산
-- =====================================================================
CREATE FUNCTION pgmover.ora_tok(s text) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  r text[] := '{}';
  m text;
  n int := length(s);
  i int := 1;
  q text;
  j int;
BEGIN
  WHILE i <= n LOOP
    m := substring(substr(s, i) FROM '^\s+');
    IF m IS NOT NULL THEN i := i + length(m); CONTINUE; END IF;
    m := substring(substr(s, i, 2) FROM '^..');
    IF m = '--' THEN
      i := i + length(substring(substr(s, i) FROM '^[^\n]*')); CONTINUE;
    ELSIF m = '/*' THEN
      j := strpos(substr(s, i), '*/');
      IF j = 0 THEN RETURN r; END IF;
      i := i + j + 1; CONTINUE;
    END IF;
    -- q'[ ... ]'  /  N'...'  /  '...'
    m := substring(substr(s, i, 4) FROM '^[nN]?[qQ]''.');
    IF m IS NOT NULL THEN
      q := translate(right(m, 1), '[({<', '])}>');
      j := strpos(substr(s, i + length(m)), q || '''');
      IF j > 0 THEN
        r := r || quote_literal(substr(s, i + length(m), j - 1));
        i := i + length(m) + j + 1; CONTINUE;
      END IF;
    END IF;
    m := substring(substr(s, i) FROM '^[nN]?''(?:[^'']|'''')*''');
    IF m IS NOT NULL THEN r := r || regexp_replace(m, '^[nN]', ''); i := i + length(m); CONTINUE; END IF;
    m := coalesce(substring(substr(s, i) FROM '^"[^"]*"'),
                  substring(substr(s, i) FROM '^\(\s*\+\s*\)'),
                  substring(substr(s, i) FROM '^(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][-+]?\d+)?'),
                  substring(substr(s, i) FROM '^[A-Za-z_\u0080-\uffff][A-Za-z0-9_$#\u0080-\uffff]*'),   -- C 로케일 DB 에서도 한글 이름 인식
                  substring(substr(s, i) FROM '^(?:\|\||::|<=|>=|<>|!=|\^=|=>|\.\.)'),
                  substr(s, i, 1));
    i := i + length(m);
    r := r || CASE WHEN m ~ '^\(\s*\+\s*\)$' THEN '(+)' WHEN m IN ('!=', '^=') THEN '<>' ELSE m END;
  END LOOP;
  RETURN r;
END $$;

-- 토큰 -> 문자열 (주요 절 앞에서 줄바꿈: 수동 작업 파일에서 읽기 쉽게)
CREATE FUNCTION pgmover.ora_untok(t text[]) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  r text := '';
  i int;
  p text := '';
  d int := 0;
  c text;
BEGIN
  FOR i IN 1 .. coalesce(cardinality(t), 0) LOOP
    c := t[i];
    IF c = ')' THEN d := d - 1; END IF;
    IF upper(c) IN ('FROM', 'WHERE', 'GROUP', 'HAVING', 'UNION', 'INTERSECT', 'EXCEPT', 'LIMIT') AND d = 0 AND r <> '' THEN
      r := r || E'\n' || c;
    ELSIF r = '' OR c IN (',', ')', '.', '::') OR p IN ('(', '.', '::')
          OR (c = '(' AND p ~ '^[A-Za-z_"\u0080-\uffff]' AND upper(p) <> ALL (pgmover.ora_kw())) THEN
      r := r || c;
    ELSE
      r := r || ' ' || c;
    END IF;
    IF c = '(' THEN d := d + 1; END IF;
    p := c;
  END LOOP;
  RETURN r;
END $$;

-- 괄호 앞에 와도 함수 이름이 아닌 단어 / 피연산자가 아닌 단어
CREATE FUNCTION pgmover.ora_kw() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
SELECT ARRAY['SELECT','FROM','WHERE','AND','OR','NOT','IN','ON','BY','THEN','ELSE','WHEN','CASE','HAVING','UNION','ALL',
  'EXCEPT','INTERSECT','MINUS','EXISTS','AS','LIKE','BETWEEN','IS','VALUES','JOIN','ANY','SOME','DISTINCT','UNIQUE','LIMIT',
  'CONNECT','PRIOR','START','WITH','USING','LATERAL','GROUP','ORDER','INNER','LEFT','RIGHT','FULL','CROSS','OUTER','NATURAL',
  'ASC','DESC','NULLS','OFFSET','FETCH','PARTITION','ESCAPE','OF','PIVOT','UNPIVOT','MODEL'] $$;

CREATE FUNCTION pgmover.ora_word(x text) RETURNS boolean LANGUAGE sql IMMUTABLE AS
$$ SELECT coalesce(x ~ '^[A-Za-z_"\u0080-\uffff]' AND upper(x) <> ALL (pgmover.ora_kw()), false) $$;

CREATE FUNCTION pgmover.ora_opend(x text) RETURNS boolean LANGUAGE sql IMMUTABLE AS
$$ SELECT coalesce(x IN (')', '(+)') OR x ~ '^[0-9.'']' AND x <> '.' OR pgmover.ora_word(x), false) $$;

CREATE FUNCTION pgmover.ora_close(t text[], i int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE d int := 0; j int;
BEGIN
  FOR j IN i .. cardinality(t) LOOP
    IF t[j] = '(' THEN d := d + 1; ELSIF t[j] = ')' THEN d := d - 1; IF d = 0 THEN RETURN j; END IF; END IF;
  END LOOP;
  RAISE EXCEPTION '괄호 짝이 안 맞음';
END $$;

CREATE FUNCTION pgmover.ora_open(t text[], i int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE d int := 0; j int;
BEGIN
  FOR j IN REVERSE i .. 1 LOOP
    IF t[j] = ')' THEN d := d + 1; ELSIF t[j] = '(' THEN d := d - 1; IF d = 0 THEN RETURN j; END IF; END IF;
  END LOOP;
  RAISE EXCEPTION '괄호 짝이 안 맞음';
END $$;

-- i 에서 시작하는 피연산자 하나의 끝 위치
CREATE FUNCTION pgmover.ora_rprim(t text[], i int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  e int := i;
  d int := 0;
  u text := upper(t[i]);
BEGIN
  IF t[i] IN ('-', '+') THEN RETURN pgmover.ora_rprim(t, i + 1); END IF;
  IF t[i] = '(' THEN e := pgmover.ora_close(t, i);
  ELSIF u = 'CASE' THEN
    LOOP
      IF upper(t[e]) = 'CASE' THEN d := d + 1; ELSIF upper(t[e]) = 'END' THEN d := d - 1; EXIT WHEN d = 0; END IF;
      e := e + 1;
      IF e > cardinality(t) THEN RAISE EXCEPTION 'CASE 의 END 가 없음'; END IF;
    END LOOP;
  ELSIF u IN ('DATE', 'TIMESTAMP', 'INTERVAL') AND t[i + 1] LIKE '''%' THEN
    e := i + 1;
    IF u = 'INTERVAL' THEN
      WHILE upper(t[e + 1]) IN ('YEAR', 'MONTH', 'DAY', 'HOUR', 'MINUTE', 'SECOND', 'TO') LOOP
        e := e + 1;
        IF t[e + 1] = '(' THEN e := pgmover.ora_close(t, e + 1); END IF;
      END LOOP;
    END IF;
  ELSIF pgmover.ora_word(t[i]) THEN
    WHILE t[e + 1] = '.' LOOP e := e + 2; END LOOP;
    IF t[e + 1] = '(' THEN
      e := pgmover.ora_close(t, e + 1);
      IF upper(t[e + 1]) = 'WITHIN' AND t[e + 3] = '(' THEN e := pgmover.ora_close(t, e + 3); END IF;
      IF upper(t[e + 1]) = 'OVER' AND t[e + 2] = '(' THEN e := pgmover.ora_close(t, e + 2); END IF;
    END IF;
  END IF;
  WHILE t[e + 1] = '::' LOOP
    e := e + 2;
    IF t[e + 1] = '(' THEN e := pgmover.ora_close(t, e + 1); END IF;
  END LOOP;
  IF t[e + 1] = '(+)' THEN e := e + 1; END IF;
  RETURN e;
END $$;

-- i 에서 끝나는 피연산자 하나의 시작 위치
CREATE FUNCTION pgmover.ora_lprim(t text[], i int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  o int;
  d int := 0;
BEGIN
  IF t[i] = '(+)' THEN RETURN pgmover.ora_lprim(t, i - 1); END IF;
  IF t[i] = ')' THEN
    o := pgmover.ora_open(t, i);
    IF t[o - 2] = '::' THEN RETURN pgmover.ora_lprim(t, o - 3); END IF;
    IF upper(t[o - 1]) = 'OVER' THEN RETURN pgmover.ora_lprim(t, o - 2); END IF;
    IF upper(t[o - 1]) = 'GROUP' AND upper(t[o - 2]) = 'WITHIN' THEN RETURN pgmover.ora_lprim(t, o - 3); END IF;
    IF NOT pgmover.ora_word(t[o - 1]) THEN RETURN o; END IF;
    o := o - 1;
    WHILE t[o - 1] = '.' LOOP o := o - 2; END LOOP;
    RETURN o;
  END IF;
  IF upper(t[i]) = 'END' THEN
    FOR o IN REVERSE i .. 1 LOOP
      IF upper(t[o]) = 'END' THEN d := d + 1; ELSIF upper(t[o]) = 'CASE' THEN d := d - 1; IF d = 0 THEN RETURN o; END IF; END IF;
    END LOOP;
  END IF;
  IF t[i - 1] = '::' THEN RETURN pgmover.ora_lprim(t, i - 2); END IF;
  IF t[i] LIKE '''%' AND upper(t[i - 1]) IN ('DATE', 'TIMESTAMP', 'INTERVAL') THEN RETURN i - 1; END IF;
  IF t[i - 1] LIKE '''%' AND upper(t[i - 2]) = 'INTERVAL' THEN RETURN i - 2; END IF;
  o := i;
  WHILE t[o - 1] = '.' LOOP o := o - 2; END LOOP;
  RETURN o;
END $$;

-- 곱셈/나눗셈까지 묶은 항
CREATE FUNCTION pgmover.ora_lterm(t text[], i int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE s int := pgmover.ora_lprim(t, i);
BEGIN
  WHILE t[s - 1] IN ('*', '/') AND pgmover.ora_opend(t[s - 2]) LOOP s := pgmover.ora_lprim(t, s - 2); END LOOP;
  RETURN s;
END $$;
CREATE FUNCTION pgmover.ora_rterm(t text[], i int) RETURNS int LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE e int := pgmover.ora_rprim(t, i);
BEGIN
  WHILE t[e + 1] IN ('*', '/') LOOP e := pgmover.ora_rprim(t, e + 2); END LOOP;
  RETURN e;
END $$;

-- 괄호 안을 최상위 콤마로 나눔 (o = 여는 괄호, c = 닫는 괄호)
CREATE FUNCTION pgmover.ora_args(t text[], o int, c int) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  r text[] := '{}';
  s int := o + 1;
  d int := 0;
  j int;
BEGIN
  IF c = o + 1 THEN RETURN r; END IF;
  FOR j IN o + 1 .. c LOOP
    IF (t[j] = ',' AND d = 0) OR j = c THEN
      r := r || array_to_string(t[s : j - 1], ' ');
      s := j + 1;
    ELSIF t[j] = '(' THEN d := d + 1;
    ELSIF t[j] = ')' THEN d := d - 1;
    END IF;
  END LOOP;
  RETURN r;
END $$;

-- 컬럼 이름 -> 종류. 같은 이름이 여러 테이블에서 다른 종류로 쓰이면 넣지 않음 (모르면 안 바꾸기 위해)
CREATE FUNCTION pgmover.ora_coltypes() RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
RETURN (SELECT coalesce(jsonb_object_agg(n, k), '{}') FROM (
  SELECT lower(column_name) AS n, min(k) AS k FROM (
    SELECT column_name,
           CASE WHEN data_type = 'DATE' OR data_type ~ '^TIMESTAMP\(\d\)$' THEN 'date'
                WHEN data_type = 'NUMBER' AND data_precision IS NOT NULL AND coalesce(data_scale, 0) = 0 THEN 'int'
                WHEN data_type IN ('NUMBER', 'FLOAT') THEN 'dec'
                WHEN data_type ~ '^(N?VARCHAR2?|N?CHAR|N?CLOB)$' THEN 'str'
                ELSE 'etc' END AS k
      FROM pgmover.oc_columns) a
   GROUP BY 1 HAVING count(DISTINCT k) = 1) b);
END $$;

-- 식의 종류: date / int / dec / str / interval / NULL(모름)
CREATE FUNCTION pgmover.ora_kind(x text, ty jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  t text[] := pgmover.ora_tok(x);
  n int := cardinality(t);
  u text;
  j int;
  c text;
BEGIN
  WHILE t[1] = '(' AND pgmover.ora_close(t, 1) = n LOOP t := t[2 : n - 1]; n := n - 2; END LOOP;
  IF n = 0 OR n IS NULL THEN RETURN NULL; END IF;
  IF t[1] IN ('-', '+') THEN RETURN pgmover.ora_kind(array_to_string(t[2:], ' '), ty); END IF;
  IF pgmover.ora_rprim(t, 1) <> n THEN
    IF pgmover.ora_rterm(t, 1) = n AND pgmover.ora_kind(array_to_string(t[: pgmover.ora_rprim(t, 1)], ' '), ty) IN ('int', 'dec') THEN RETURN 'dec'; END IF;
    RETURN NULL;
  END IF;
  -- 마지막 캐스트
  j := n;
  IF t[j] = ')' THEN j := pgmover.ora_open(t, j) - 1; END IF;
  IF t[j - 1] = '::' THEN
    c := lower(t[j]);
    RETURN CASE WHEN c = 'timestamp' THEN 'date' WHEN c = 'interval' THEN 'interval' WHEN c = 'numeric' THEN 'dec'
                WHEN c IN ('text', 'varchar', 'char') THEN 'str' WHEN c IN ('int', 'bigint') THEN 'int' END;
  END IF;
  u := upper(t[1]);
  IF t[1] LIKE '''%' THEN RETURN 'str'; END IF;
  IF t[1] ~ '^[0-9.]' THEN RETURN CASE WHEN t[1] ~ '^\d+$' THEN 'int' ELSE 'dec' END; END IF;
  IF u IN ('LOCALTIMESTAMP', 'CURRENT_TIMESTAMP') OR (u IN ('DATE', 'TIMESTAMP') AND t[2] LIKE '''%') THEN RETURN 'date'; END IF;
  IF u = 'INTERVAL' THEN RETURN 'interval'; END IF;
  IF t[n] = ')' AND t[2] = '(' THEN
    IF u IN ('COALESCE', 'MAX', 'MIN', 'NULLIF', 'GREATEST', 'LEAST', 'FIRST_VALUE', 'LAST_VALUE', 'LAG', 'LEAD', 'SUM', 'ABS', 'MOD') THEN
      RETURN pgmover.ora_kind((pgmover.ora_args(t, 2, pgmover.ora_close(t, 2)))[1], ty);
    END IF;
    RETURN CASE WHEN u IN ('COUNT', 'LENGTH', 'STRPOS', 'OCTET_LENGTH', 'ROW_NUMBER', 'RANK', 'DENSE_RANK', 'SIGN') THEN 'int'
                WHEN u IN ('AVG', 'EXTRACT', 'MONTHS_BETWEEN') THEN 'dec'
                WHEN u IN ('TO_CHAR', 'UPPER', 'LOWER', 'SUBSTR', 'TRIM', 'LTRIM', 'RTRIM', 'REPLACE', 'CONCAT', 'LPAD', 'RPAD',
                           'INITCAP', 'STRING_AGG', 'REGEXP_REPLACE') THEN 'str' END;
  END IF;
  IF n % 2 = 1 AND pgmover.ora_word(t[n]) THEN
    RETURN nullif(ty ->> lower(btrim(t[n], '"')), 'etc');
  END IF;
  RETURN NULL;
END $$;

-- 숫자를 오라클처럼 문자로: 12.50 -> 12.5, 0.5 -> .5   (정수/문자/모르는 것은 그대로 text)
CREATE FUNCTION pgmover.ora_as_text(x text, ty jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE k text := pgmover.ora_kind(x, ty);
BEGIN
  IF k = 'dec' THEN
    RETURN format('regexp_replace ( ( trim_scale ( ( %s ) :: numeric ) ) :: text , ''^(-?)0\.'' , ''\1.'' )', x);
  ELSIF k = 'str' THEN RETURN x;
  END IF;
  RETURN format('( %s ) :: text', x);
END $$;

-- TRUNC(날짜, 형식) 의 형식 -> date_trunc 단위 (NULL = 안 바꿈. DAY/DY/D 는 NLS 에 따라 시작 요일이 다름)
CREATE FUNCTION pgmover.ora_trunc_unit(f text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
SELECT CASE WHEN f IN ('DD', 'DDD', 'J') THEN 'day' WHEN f IN ('MM', 'MON', 'MONTH', 'RM') THEN 'month'
            WHEN f IN ('SYYYY', 'YYYY', 'YEAR', 'SYEAR', 'YYY', 'YY', 'Y') THEN 'year' WHEN f = 'Q' THEN 'quarter'
            WHEN f = 'IW' THEN 'week' WHEN f IN ('HH', 'HH12', 'HH24') THEN 'hour' WHEN f = 'MI' THEN 'minute' END
$$;

-- 함수 하나 변환. NULL = 안 바꿈.  ctx: view / expr(CHECK, default) / index
CREATE FUNCTION pgmover.ora_fn(f text, a text[], ty jsonb, ctx text, sch text) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  n int := coalesce(cardinality(a), 0);
  r text;
  k int;
  lit text;
BEGIN
  CASE f
  WHEN 'DECODE' THEN
    IF n < 3 THEN RETURN NULL; END IF;
    r := '( CASE';
    k := 2;
    WHILE k + 1 <= n LOOP
      r := r || format(' WHEN %s THEN %s',
             CASE WHEN upper(a[k]) = 'NULL' OR a[k] = '''''' THEN format('( %s ) IS NULL', a[1])
                  WHEN a[k] ~ '^(''.*''|[-+]? ?[0-9.]+)$' THEN format('( %s ) = %s', a[1], a[k])
                  ELSE format('( %s ) IS NOT DISTINCT FROM ( %s )', a[1], a[k]) END, a[k + 1]);
      k := k + 2;
    END LOOP;
    IF k = n THEN r := r || ' ELSE ' || a[n]; END IF;
    RETURN r || ' END )';
  WHEN 'NVL2' THEN
    IF n = 3 THEN RETURN format('( CASE WHEN ( %s ) IS NOT NULL THEN %s ELSE %s END )', a[1], a[2], a[3]); END IF;
  WHEN 'ADD_MONTHS' THEN
    -- 월말이면 결과도 월말 (오라클 규칙). d + interval '1 month' 만 쓰면 2/28 -> 3/28 이 됨
    IF n = 2 AND pgmover.ora_kind(a[1], ty) = 'date' THEN
      RETURN format('( ( CASE WHEN date_trunc ( ''month'' , %1$s ) <> date_trunc ( ''month'' , %1$s + interval ''1 day'' ) '
                    'THEN date_trunc ( ''month'' , %1$s ) + ( ( %2$s ) + 1 ) * interval ''1 month'' - interval ''1 day'' + ( %1$s - date_trunc ( ''day'' , %1$s ) ) '
                    'ELSE %1$s + ( %2$s ) * interval ''1 month'' END ) :: timestamp ( 0 ) )', a[1],
                    CASE WHEN a[2] ~ '^[-+]? ?\d+$' OR pgmover.ora_kind(a[2], ty) = 'int' THEN a[2] ELSE format('trunc ( %s )', a[2]) END);
    END IF;
  WHEN 'LAST_DAY' THEN
    IF n = 1 AND pgmover.ora_kind(a[1], ty) = 'date' THEN
      RETURN format('( ( date_trunc ( ''month'' , %1$s ) + interval ''1 month'' - interval ''1 day'' + ( %1$s - date_trunc ( ''day'' , %1$s ) ) ) :: timestamp ( 0 ) )', a[1]);
    END IF;
  WHEN 'MONTHS_BETWEEN' THEN
    -- 일(日)이 같거나 둘 다 월말이면 정수, 아니면 시분초까지 넣어 31 로 나눔 (오라클 규칙)
    IF n = 2 AND pgmover.ora_kind(a[1], ty) = 'date' AND pgmover.ora_kind(a[2], ty) = 'date' THEN
      r := '( ( extract ( year FROM %1$s ) - extract ( year FROM %2$s ) ) * 12 + extract ( month FROM %1$s ) - extract ( month FROM %2$s ) '
           '+ CASE WHEN extract ( day FROM %1$s ) = extract ( day FROM %2$s ) '
           'OR ( extract ( day FROM %1$s + interval ''1 day'' ) = 1 AND extract ( day FROM %2$s + interval ''1 day'' ) = 1 ) THEN 0 '
           'ELSE ( extract ( day FROM %1$s ) - extract ( day FROM %2$s ) '
           '+ extract ( epoch FROM ( %1$s - date_trunc ( ''day'' , %1$s ) ) - ( %2$s - date_trunc ( ''day'' , %2$s ) ) ) / 86400.0 ) / 31.0 END )';
      RETURN format(r, a[1], a[2]);
    END IF;
  WHEN 'TRUNC' THEN
    IF pgmover.ora_kind(a[1], ty) = 'date' THEN
      lit := CASE WHEN n = 1 THEN 'day' WHEN n = 2 AND a[2] ~ '^''.*''$' THEN pgmover.ora_trunc_unit(upper(btrim(a[2], ''''))) END;
      IF lit IS NOT NULL THEN RETURN format('( ( date_trunc ( %L , %s ) ) :: timestamp ( 0 ) )', lit, a[1]); END IF;
    END IF;
  WHEN 'INSTR' THEN
    IF n = 2 OR (n = 3 AND a[3] = '1') OR (n = 4 AND a[3] = '1' AND a[4] = '1') THEN RETURN format('strpos ( %s , %s )', a[1], a[2]); END IF;
  WHEN 'SUBSTR' THEN
    IF n NOT IN (2, 3) THEN RETURN NULL; END IF;
    IF a[2] ~ '^- ?\d+$' THEN                          -- 뒤에서부터. PostgreSQL substr 은 음수 뜻이 다름
      lit := regexp_replace(a[2], '\D', '', 'g');
      RETURN format('( CASE WHEN length ( %1$s ) >= %2$s THEN %3$s END )', a[1], lit,
               CASE WHEN n = 2 THEN format('right ( %s , %s )', a[1], lit)
                    ELSE format('substr ( right ( %s , %s ) , 1 , %s )', a[1], lit, a[3]) END);
    ELSIF a[2] ~ '^\d+$' OR pgmover.ora_kind(a[2], ty) = 'int' THEN
      r := format('substr ( %s , %s%s )', a[1], CASE WHEN a[2] = '0' THEN '1' ELSE a[2] END, CASE WHEN n = 3 THEN ' , ' || a[3] ELSE '' END);
      -- 오라클은 빈 결과가 NULL. 인덱스 식은 조회 조건과 모양이 같아야 해서 감싸지 않음
      RETURN CASE WHEN ctx = 'view' THEN format('nullif ( %s , '''' )', r) ELSE r END;
    END IF;
  WHEN 'REPLACE' THEN
    -- 오라클: 3번째가 없거나 NULL 이면 지움 / PostgreSQL: NULL 이면 결과가 NULL
    IF n = 2 OR (n = 3 AND (upper(a[3]) = 'NULL' OR a[3] = '''''')) THEN r := format('replace ( %s , %s , '''' )', a[1], a[2]);
    ELSIF n = 3 THEN r := format('replace ( %s , %s , %s )', a[1], a[2], a[3]);
    ELSE RETURN NULL; END IF;
    RETURN CASE WHEN ctx = 'view' THEN format('nullif ( %s , '''' )', r) ELSE r END;
  WHEN 'TRIM', 'LTRIM', 'RTRIM' THEN
    IF ctx = 'view' THEN RETURN format('nullif ( %s ( %s ) , '''' )', lower(f), array_to_string(a, ' , ')); END IF;
  WHEN 'CONCAT' THEN
    IF ctx = 'view' AND n = 2 THEN RETURN format('nullif ( concat ( %s , %s ) , '''' )', pgmover.ora_as_text(a[1], ty), pgmover.ora_as_text(a[2], ty)); END IF;
  WHEN 'LPAD', 'RPAD' THEN
    IF n IN (2, 3) THEN
      RETURN format('%s ( %s , %s )', lower(f), pgmover.ora_as_text(a[1], ty), array_to_string(a[2:], ' , '));
    END IF;
  WHEN 'LENGTHB' THEN
    IF n = 1 THEN RETURN format('octet_length ( %s )', a[1]); END IF;
  WHEN 'GREATEST', 'LEAST' THEN
    -- 오라클은 하나라도 NULL 이면 NULL, PostgreSQL 은 NULL 을 무시
    SELECT string_agg(format('( %s ) IS NULL', x), ' OR ') INTO lit FROM unnest(a) x WHERE x !~ '^(''.*''|[0-9.]+)$';
    r := format('%s ( %s )', lower(f), array_to_string(a, ' , '));
    IF lit IS NOT NULL THEN r := format('CASE WHEN %s THEN NULL ELSE %s END', lit, r); END IF;
    RETURN CASE WHEN pgmover.ora_kind(a[1], ty) = 'date' THEN format('( ( %s ) :: timestamp )', r) ELSE format('( %s )', r) END;
  WHEN 'TO_NUMBER' THEN
    IF n = 1 THEN RETURN format('( ( %s ) :: numeric )', a[1]); END IF;
  WHEN 'TO_CHAR' THEN
    IF n = 1 AND pgmover.ora_kind(a[1], ty) IN ('int', 'dec', 'str') THEN RETURN format('( %s )', pgmover.ora_as_text(a[1], ty)); END IF;
    IF n = 2 AND ctx = 'index' AND pgmover.ora_kind(a[1], ty) = 'date' THEN
      RETURN format('%s . ora_to_char ( %s , %s )', quote_ident(sch), a[1], a[2]);
    END IF;
  WHEN 'TO_DATE', 'TO_TIMESTAMP' THEN
    -- PostgreSQL to_date 는 시분초를 버리므로 to_timestamp 로. RR 과 형식 없는 것은 결과가 달라질 수 있어 일부러 실패시킴
    IF n >= 2 AND a[2] ~ '^''.*''$' AND upper(a[2]) !~ '(^|[^R])RR([^R]|$)' THEN
      RETURN format('( ( to_timestamp ( %s , %s ) ) :: timestamp%s )', a[1],
                    regexp_replace(a[2], 'S?YYYY|RRRR', 'YYYY', 'gi'), CASE WHEN f = 'TO_DATE' THEN ' ( 0 )' ELSE '' END);
    END IF;
    RETURN format('oracle_%s_nls_or_rr ( %s )', lower(f), array_to_string(a, ' , '));
  WHEN 'NUMTODSINTERVAL', 'NUMTOYMINTERVAL' THEN
    IF n = 2 AND a[2] ~ '^''[A-Za-z]+''$' THEN RETURN format('( ( ( %s ) * interval %L ) :: interval )', a[1], '1 ' || lower(btrim(a[2], ''''))); END IF;
  WHEN 'SYS_GUID' THEN RETURN 'decode ( replace ( ( gen_random_uuid ( ) ) :: text , ''-'' , '''' ) , ''hex'' )';
  WHEN 'BITAND' THEN
    IF n = 2 THEN RETURN format('( ( %s ) :: bigint & ( %s ) :: bigint )', a[1], a[2]); END IF;
  WHEN 'CAST' THEN
    IF n = 1 THEN
      r := upper(substring(a[1] FROM '\s[Aa][Ss]\s+((?:[A-Za-z0-9]+)(?:\s*\([^()]*\))?)$'));
      lit := regexp_replace(a[1], '\s[Aa][Ss]\s+(?:[A-Za-z0-9]+)(?:\s*\([^()]*\))?$', '');
      r := CASE WHEN r = 'DATE' THEN 'timestamp ( 0 )' WHEN r IN ('INTEGER', 'INT', 'SMALLINT') THEN 'numeric ( 38 )'
                WHEN r ~ '^NUMBER' THEN regexp_replace(r, '^NUMBER', 'numeric')
                WHEN r ~ '^N?VARCHAR2' THEN regexp_replace(regexp_replace(r, '^N?VARCHAR2', 'varchar'), ' (CHAR|BYTE) ?\)', ' )')
                WHEN r IN ('CLOB', 'NCLOB') THEN 'text' WHEN r = 'BINARY_DOUBLE' THEN 'float8' WHEN r = 'BINARY_FLOAT' THEN 'float4' END;
      IF r IS NOT NULL THEN RETURN format('( ( %s ) :: %s )', lit, r); END IF;
    END IF;
  ELSE NULL;
  END CASE;
  RETURN NULL;
END $$;

-- 조회 블록의 절 위치. b = SELECT 위치
CREATE FUNCTION pgmover.ora_block(t text[], b int, OUT e int, OUT p_from int, OUT p_where int, OUT p_tail int, OUT setop boolean)
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  d int := 0;
  j int;
  u text;
BEGIN
  setop := upper(coalesce(t[b - 1], '')) IN ('UNION', 'ALL', 'INTERSECT', 'EXCEPT', 'MINUS');
  e := cardinality(t);
  FOR j IN b + 1 .. cardinality(t) LOOP
    u := upper(t[j]);
    IF u = '(' THEN d := d + 1;
    ELSIF u = ')' THEN d := d - 1; IF d < 0 THEN e := j - 1; EXIT; END IF;
    ELSIF d = 0 THEN
      IF u IN ('UNION', 'INTERSECT', 'EXCEPT', 'MINUS') THEN setop := true; e := j - 1; EXIT;
      ELSIF u = 'FROM' AND p_from IS NULL THEN p_from := j;
      ELSIF u = 'WHERE' AND p_from IS NOT NULL AND p_where IS NULL THEN p_where := j;
      ELSIF u IN ('GROUP', 'HAVING', 'ORDER', 'CONNECT', 'START', 'FETCH', 'LIMIT', 'FOR', 'WITH', 'MODEL', 'PIVOT', 'UNPIVOT')
            AND p_from IS NOT NULL AND p_tail IS NULL THEN p_tail := j;
      END IF;
    END IF;
  END LOOP;
END $$;

-- 범위 [s, e] 를 최상위 구분자(콤마 또는 AND)로 나눔. AND 로 나눌 때 최상위 OR 가 있으면 NULL
CREATE FUNCTION pgmover.ora_parts(t text[], s int, e int, sep text) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  r text[] := '{}';
  b int := s;
  d int := 0;
  btw int := 0;
  u text;
  j int;
BEGIN
  FOR j IN s .. e LOOP
    u := upper(t[j]);
    IF u IN ('(', 'CASE') THEN d := d + 1;
    ELSIF u IN (')', 'END') THEN d := d - 1;
    ELSIF d = 0 AND u = 'BETWEEN' THEN btw := btw + 1;
    ELSIF d = 0 AND u = 'OR' AND sep = 'AND' THEN RETURN NULL;
    ELSIF d = 0 AND u = sep THEN
      IF sep = 'AND' AND btw > 0 THEN btw := btw - 1;
      ELSE r := r || array_to_string(t[b : j - 1], ' '); b := j + 1; END IF;
    END IF;
  END LOOP;
  RETURN r || array_to_string(t[b : e], ' ');
END $$;

-- (+) 외부조인 -> LEFT JOIN. 모양이 단순하지 않으면 그대로 둠
CREATE FUNCTION pgmover.ora_outer_join(t text[], b int) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  k       record;
  items   text[];
  al      text[] := '{}';
  conj    text[];
  stay    text[] := '{}';
  ont     text[];             -- 별칭별 ON 조건
  done    text[] := '{}';
  outs    text[] := '{}';
  x       text;
  x2      text;
  tk      text[];
  o       text;
  i       int;
  j       int;
  moved   boolean;
  f       text;
  ok      boolean;
  reorder boolean := false;
BEGIN
  SELECT * INTO k FROM pgmover.ora_block(t, b);
  IF k.p_from IS NULL OR k.p_where IS NULL OR NOT ('(+)' = ANY (t[k.p_where : coalesce(k.p_tail - 1, k.e)])) THEN RETURN t; END IF;
  items := pgmover.ora_parts(t, k.p_from + 1, k.p_where - 1, ',');
  FOREACH x IN ARRAY items LOOP
    tk := pgmover.ora_tok(x);
    IF 'JOIN' = ANY (SELECT upper(v) FROM unnest(tk) v) AND tk[1] <> '(' THEN RETURN t; END IF;
    o := tk[cardinality(tk)];
    IF NOT pgmover.ora_word(o) THEN RETURN t; END IF;
    al := al || lower(btrim(o, '"'));
  END LOOP;
  IF (SELECT count(DISTINCT v) FROM unnest(al) v) <> cardinality(al) THEN RETURN t; END IF;
  conj := pgmover.ora_parts(t, k.p_where + 1, coalesce(k.p_tail - 1, k.e), 'AND');
  IF conj IS NULL THEN RETURN t; END IF;
  ont := array_fill(NULL::text, ARRAY[cardinality(al)]);
  FOREACH x IN ARRAY conj LOOP
    tk := pgmover.ora_tok(x);
    IF NOT ('(+)' = ANY (tk)) THEN stay := stay || x; CONTINUE; END IF;
    o := NULL;
    FOR i IN 1 .. cardinality(tk) LOOP
      IF tk[i] = '(+)' THEN
        IF tk[i - 2] IS DISTINCT FROM '.' THEN RETURN t; END IF;
        x2 := lower(btrim(tk[i - 3], '"'));
        IF o IS NOT NULL AND o <> x2 THEN RETURN t; END IF;
        o := x2;
      END IF;
    END LOOP;
    j := array_position(al, o);
    IF j IS NULL THEN RETURN t; END IF;
    ont[j] := concat_ws(' AND ', ont[j], array_to_string(array_remove(tk, '(+)'), ' '));
    IF NOT (o = ANY (outs)) THEN outs := outs || o; END IF;
  END LOOP;
  FOR i IN 1 .. cardinality(al) LOOP
    IF NOT (al[i] = ANY (outs)) THEN
      f := CASE WHEN f IS NULL THEN items[i] ELSE f || ' CROSS JOIN ' || items[i] END;
      done := done || al[i];
    END IF;
  END LOOP;
  IF f IS NULL THEN RETURN t; END IF;
  LOOP
    moved := false;
    FOR i IN 1 .. cardinality(al) LOOP
      CONTINUE WHEN al[i] = ANY (done);
      tk := pgmover.ora_tok(ont[i]);
      ok := true;
      FOR j IN 2 .. cardinality(tk) LOOP
        IF tk[j] = '.' THEN
          x2 := lower(btrim(tk[j - 1], '"'));
          IF x2 <> al[i] AND x2 = ANY (al) AND NOT (x2 = ANY (done)) THEN ok := false; END IF;
        END IF;
      END LOOP;
      IF ok THEN
        f := f || ' LEFT JOIN ' || items[i] || ' ON ' || ont[i];
        done := done || al[i];
        moved := true;
      END IF;
    END LOOP;
    EXIT WHEN NOT moved;
  END LOOP;
  IF cardinality(done) <> cardinality(al) THEN RETURN t; END IF;
  -- SELECT * 이면 컬럼 순서가 FROM 순서를 따르므로 순서가 바뀌면 안 됨
  IF done <> al AND EXISTS (SELECT FROM generate_series(b, k.p_from) g WHERE t[g] = '*' AND upper(t[g - 1]) IN ('SELECT', ',')) THEN RETURN t; END IF;
  RETURN t[: k.p_from] || pgmover.ora_tok(f)
         || CASE WHEN cardinality(stay) > 0 THEN ARRAY['WHERE'] || pgmover.ora_tok(array_to_string(stay, ' AND ')) ELSE '{}' END
         || coalesce(t[coalesce(k.p_tail, k.e + 1) :], '{}');
END $$;

-- WHERE ROWNUM <= n -> LIMIT n, SELECT 목록의 ROWNUM -> row_number() OVER ()
--   ROWNUM 은 정렬/집계 전에 매겨지므로 같은 블록에 ORDER BY, GROUP BY, 집계, DISTINCT 가 있으면 그대로 둠
CREATE FUNCTION pgmover.ora_rownum(t text[], b int) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  k     record;
  conj  text[];
  stay  text[] := '{}';
  x     text;
  m     text[];
  lim   numeric;
  j     int;
  d     int := 0;
  sel   text[];
  n     text;
BEGIN
  SELECT * INTO k FROM pgmover.ora_block(t, b);
  IF k.p_from IS NULL THEN RETURN t; END IF;
  FOR j IN b .. k.e LOOP
    IF t[j] = '(' THEN d := d + 1; ELSIF t[j] = ')' THEN d := d - 1;
    ELSIF d = 0 AND upper(t[j]) = 'ROWNUM' THEN n := 'y'; END IF;
  END LOOP;
  IF n IS NULL THEN RETURN t; END IF;
  sel := t[b + 1 : k.p_from - 1];
  IF k.setop OR k.p_tail IS NOT NULL OR upper(sel[1]) IN ('DISTINCT', 'UNIQUE')
     OR EXISTS (SELECT FROM unnest(sel) WITH ORDINALITY u(v, o)
                 WHERE upper(v) IN ('COUNT', 'SUM', 'MIN', 'MAX', 'AVG', 'LISTAGG', 'STRING_AGG', 'STDDEV', 'VARIANCE', 'OVER') AND
                       (sel[o + 1] = '(')) THEN RETURN t; END IF;
  IF k.p_where IS NOT NULL THEN
    conj := pgmover.ora_parts(t, k.p_where + 1, k.e, 'AND');
    IF conj IS NULL THEN RETURN t; END IF;
    FOREACH x IN ARRAY conj LOOP
      m := regexp_match(x, '^ROWNUM (<=|<|=) (\d+)$', 'i');
      IF m IS NULL THEN
        IF x ~* '\mROWNUM\M' THEN RETURN t; END IF;
        stay := stay || x;
      ELSIF m[1] = '=' AND m[2] <> '1' THEN RETURN t;
      ELSE lim := least(lim, m[2]::numeric - CASE WHEN m[1] = '<' THEN 1 ELSE 0 END);
      END IF;
    END LOOP;
  END IF;
  d := 0;
  FOR j IN 1 .. coalesce(cardinality(sel), 0) LOOP
    IF sel[j] = '(' THEN d := d + 1; ELSIF sel[j] = ')' THEN d := d - 1; END IF;
    IF d = 0 AND upper(sel[j]) = 'ROWNUM' THEN
      sel[j] := 'row_number ( ) OVER ( )' || CASE WHEN sel[j + 1] IS NULL OR sel[j + 1] = ',' THEN ' AS ROWNUM' ELSE '' END;
    END IF;
  END LOOP;
  RETURN t[: b] || pgmover.ora_tok(array_to_string(sel, ' ')) || t[k.p_from : coalesce(k.p_where - 1, k.e)]
         || CASE WHEN cardinality(stay) > 0 THEN ARRAY['WHERE'] || pgmover.ora_tok(array_to_string(stay, ' AND ')) ELSE '{}' END
         || CASE WHEN lim IS NOT NULL THEN ARRAY['LIMIT', greatest(lim, 0)::text] ELSE '{}' END
         || coalesce(t[k.e + 1 :], '{}');
END $$;

-- CONNECT BY -> WITH RECURSIVE
--   FROM 자리에 재귀 결과를 넣고 원래 별칭을 붙임 -> SELECT / WHERE / GROUP BY 는 거의 그대로 둠 (WHERE 는 오라클처럼 재귀가 끝난 뒤 적용)
--   LEVEL, PRIOR, NOCYCLE, CONNECT_BY_ROOT, SYS_CONNECT_BY_PATH, CONNECT_BY_ISLEAF, ORDER SIBLINGS BY, FROM DUAL CONNECT BY LEVEL <= n
--   ORDER BY 가 없으면 오라클이 주는 순서(부모 바로 아래 자식)로 정렬
--   안 바꾸는 것: FROM 에 테이블이 둘 이상, WHERE 의 ROWNUM, CONNECT_BY_ISCYCLE
CREATE FUNCTION pgmover.ora_connect_by(t text[], b int) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  e       int;
  d       int := 0;
  j       int;
  u       text;
  pf      int;  pw int;  ps int;  pc int;  pt int;     -- FROM / WHERE / START / CONNECT / 나머지 절
  cut     int[];
  setop   boolean := upper(coalesce(t[b - 1], '')) IN ('UNION', 'ALL', 'INTERSECT', 'EXCEPT', 'MINUS');
  sel     text[];
  src     text[];
  whr     text[] := '{}';
  startc  text[] := '{}';
  con     text[];
  tail    text[] := '{}';
  sib     text := '';
  nocycle boolean := false;
  dual    boolean := false;
  al      text;
  pri     text[] := '{}';                               -- PRIOR 식
  roots   text[] := '{}';                               -- CONNECT_BY_ROOT 식
  paths   text[] := '{}';                               -- SYS_CONNECT_BY_PATH 식
  seps    text[] := '{}';
  leaf    boolean := false;
  star    boolean := false;
  c1      text;                                         -- 시작 행 컬럼
  c2      text;                                         -- 재귀 행 컬럼
  ex      text;                                         -- 재귀 쪽에서 볼 컬럼 (pgmover_ 로 시작하는 것만 -> 원래 컬럼과 이름이 안 겹침)
  cond    text;
  q       text;
  agg     boolean;
  r       record;
  part    int;
  x       text[];
  o       text[];
  k       int;
BEGIN
  e := cardinality(t);
  FOR j IN b + 1 .. cardinality(t) LOOP
    u := upper(t[j]);
    IF u = '(' THEN d := d + 1;
    ELSIF u = ')' THEN d := d - 1; IF d < 0 THEN e := j - 1; EXIT; END IF;
    ELSIF d = 0 THEN
      IF u IN ('UNION', 'INTERSECT', 'EXCEPT', 'MINUS') THEN setop := true; e := j - 1; EXIT;
      ELSIF u = 'FROM' AND pf IS NULL THEN pf := j;
      ELSIF u = 'WHERE' AND pw IS NULL THEN pw := j;
      ELSIF u = 'START' AND upper(t[j + 1]) = 'WITH' AND ps IS NULL THEN ps := j;
      ELSIF u = 'CONNECT' AND upper(t[j + 1]) = 'BY' AND pc IS NULL THEN pc := j;
      ELSIF u IN ('GROUP', 'HAVING', 'ORDER', 'FETCH', 'OFFSET', 'FOR', 'WITH', 'MODEL') AND upper(t[j - 1]) <> 'START' AND pt IS NULL THEN pt := j;
      END IF;
    END IF;
  END LOOP;
  IF pc IS NULL THEN RETURN t; END IF;

  -- 절 나누기: 각 절은 다음 절 시작 전까지
  cut := ARRAY[pf, pw, ps, pc, pt, e + 1];
  sel := t[b + 1 : coalesce(pf, (SELECT min(v) FROM unnest(cut) v)) - 1];
  IF pf IS NOT NULL THEN src := t[pf + 1 : (SELECT min(v) FROM unnest(cut) v WHERE v > pf) - 1]; END IF;
  IF pw IS NOT NULL THEN whr := t[pw + 1 : (SELECT min(v) FROM unnest(cut) v WHERE v > pw) - 1]; END IF;
  IF ps IS NOT NULL THEN startc := t[ps + 2 : (SELECT min(v) FROM unnest(cut) v WHERE v > ps) - 1]; END IF;
  con := t[pc + 2 : (SELECT min(v) FROM unnest(cut) v WHERE v > pc) - 1];
  IF pt IS NOT NULL THEN tail := t[pt : e]; END IF;
  IF upper(con[1]) = 'NOCYCLE' THEN nocycle := true; con := con[2:]; END IF;
  IF upper(tail[1]) = 'ORDER' AND upper(tail[2]) = 'SIBLINGS' THEN
    sib := 'ORDER BY ' || array_to_string(tail[4:], ' ');
    tail := '{}';
  END IF;

  -- FROM: 테이블(또는 서브쿼리) 하나만
  IF src IS NULL THEN
    dual := true; al := 'pgmover_dual'; src := ARRAY['(', 'SELECT', '1', 'AS', 'pgmover_x', ')', 'pgmover_dual'];
  ELSE
    d := 0;
    FOREACH u IN ARRAY src LOOP
      IF u = '(' THEN d := d + 1; ELSIF u = ')' THEN d := d - 1;
      ELSIF d = 0 AND (u = ',' OR upper(u) = 'JOIN') THEN RETURN t; END IF;
    END LOOP;
    al := src[cardinality(src)];
    IF al = ')' THEN
      IF src[1] <> '(' THEN RETURN t; END IF;
      al := 'pgmover_s'; src := src || al;
    ELSIF NOT pgmover.ora_word(al) THEN RETURN t; END IF;
  END IF;
  IF EXISTS (SELECT FROM unnest(whr) v WHERE upper(v) = 'ROWNUM') THEN RETURN t; END IF;

  -- 식 안의 계층 전용 문법을 컬럼으로. part 1: START WITH  2: CONNECT BY  3: SIBLINGS  4: SELECT  5: WHERE  6: 나머지
  FOR part IN 1 .. 6 LOOP
    x := CASE part WHEN 1 THEN startc WHEN 2 THEN con WHEN 3 THEN pgmover.ora_tok(sib) WHEN 4 THEN sel WHEN 5 THEN whr ELSE tail END;
    o := '{}';
    j := 1;
    d := 0;
    WHILE j <= coalesce(cardinality(x), 0) LOOP
      u := upper(x[j]);
      IF u = '(' THEN d := d + 1; ELSIF u = ')' THEN d := d - 1; END IF;
      IF x[j - 1] = '.' OR x[j] LIKE '"%' THEN o := o || x[j];
      ELSIF u = 'CONNECT_BY_ISCYCLE' THEN RETURN t;
      ELSIF u = 'LEVEL' OR (u = 'ROWNUM' AND part = 2 AND dual) THEN
        o := o || CASE WHEN part = 1 THEN ARRAY['1'] WHEN part = 2 THEN ARRAY['(', 'pgmover_h', '.', 'pgmover_lv', '+', '1', ')']
                       WHEN part = 3 THEN ARRAY['pgmover_lv'] ELSE ARRAY[al, '.', 'pgmover_lv'] END;
        IF part = 3 THEN RETURN t; END IF;                                  -- 형제는 LEVEL 이 같아 의미 없음
        IF part = 4 AND d = 0 AND coalesce(x[j - 1], ',') IN (',') AND coalesce(x[j + 1], ',') = ',' THEN o := o || ARRAY['AS', 'LEVEL']; END IF;
      ELSIF u = 'ROWNUM' THEN
        IF part <> 4 OR cardinality(tail) > 0 THEN RETURN t; END IF;
        o := o || pgmover.ora_tok(format('row_number ( ) OVER ( ORDER BY %s . pgmover_ord )', al));
        IF d = 0 AND coalesce(x[j - 1], ',') = ',' AND coalesce(x[j + 1], ',') = ',' THEN o := o || ARRAY['AS', 'ROWNUM']; END IF;
      ELSIF u = 'CONNECT_BY_ISLEAF' THEN
        IF part < 4 THEN RETURN t; END IF;
        leaf := true;
        o := o || ARRAY[al, '.', 'pgmover_leaf'];
        IF part = 4 AND d = 0 AND coalesce(x[j - 1], ',') = ',' AND coalesce(x[j + 1], ',') = ',' THEN o := o || ARRAY['AS', 'CONNECT_BY_ISLEAF']; END IF;
      ELSIF u IN ('PRIOR', 'CONNECT_BY_ROOT') THEN
        k := pgmover.ora_rprim(x, j + 1);
        c1 := array_to_string(x[j + 1 : k], ' ');
        IF part IN (1, 3) OR (u = 'CONNECT_BY_ROOT' AND part = 2) OR c1 ~* '\m(LEVEL|PRIOR|ROWNUM)\M' THEN RETURN t; END IF;
        IF u = 'PRIOR' THEN
          IF array_position(pri, c1) IS NULL THEN pri := pri || c1; END IF;
          o := o || CASE WHEN part = 2 THEN ARRAY['pgmover_h', '.', 'pgmover_p' || array_position(pri, c1)]
                         ELSE ARRAY[al, '.', 'pgmover_q' || array_position(pri, c1)] END;
        ELSE
          IF array_position(roots, c1) IS NULL THEN roots := roots || c1; END IF;
          o := o || ARRAY[al, '.', 'pgmover_r' || array_position(roots, c1)];
        END IF;
        j := k;
      ELSIF u = 'SYS_CONNECT_BY_PATH' AND x[j + 1] = '(' THEN
        k := pgmover.ora_close(x, j + 1);
        IF part < 4 OR cardinality(pgmover.ora_args(x, j + 1, k)) <> 2 THEN RETURN t; END IF;
        paths := paths || (pgmover.ora_args(x, j + 1, k))[1];
        seps := seps || (pgmover.ora_args(x, j + 1, k))[2];
        IF paths[cardinality(paths)] ~* '\m(LEVEL|PRIOR|ROWNUM)\M' THEN RETURN t; END IF;
        o := o || ARRAY[al, '.', 'pgmover_t' || cardinality(paths)];
        j := k;
      ELSIF part = 4 AND u = '*' AND (upper(coalesce(x[j - 1], ',')) = ',') THEN
        star := true;
        o := o || ARRAY['(', al, '.', 'pgmover_row', ')', '.', '*'];
      ELSIF part = 4 AND lower(btrim(x[j], '"')) = lower(btrim(al, '"')) AND x[j + 1] = '.' AND x[j + 2] = '*' THEN
        star := true;
        o := o || ARRAY['(', al, '.', 'pgmover_row', ')', '.', '*'];
        j := j + 2;
      ELSE o := o || x[j];
      END IF;
      j := j + 1;
    END LOOP;
    CASE part WHEN 1 THEN startc := o; WHEN 2 THEN con := o; WHEN 3 THEN sib := array_to_string(o, ' ');
              WHEN 4 THEN sel := o; WHEN 5 THEN whr := o; ELSE tail := o; END CASE;
  END LOOP;

  -- 재귀 쿼리 조립
  c1 := format('%s . * , 1 AS pgmover_lv , ARRAY [ row_number ( ) OVER ( %s ) ] AS pgmover_ord', al, sib);
  c2 := format('%s . * , pgmover_h . pgmover_lv + 1 , array_append ( pgmover_h . pgmover_ord , row_number ( ) OVER ( %s ) )', al, sib);
  ex := 'pgmover_lv , pgmover_ord';
  IF star THEN
    c1 := c1 || format(' , %s AS pgmover_row', al);
    c2 := c2 || format(' , %s', al);
  END IF;
  FOR k IN 1 .. cardinality(pri) LOOP
    c1 := c1 || format(' , %s AS pgmover_p%s , CASE WHEN false THEN %s END AS pgmover_q%s', pri[k], k, pri[k], k);
    c2 := c2 || format(' , %s , pgmover_h . pgmover_p%s', pri[k], k);
    ex := ex || format(' , pgmover_p%s', k);
  END LOOP;
  FOR k IN 1 .. cardinality(roots) LOOP
    c1 := c1 || format(' , %s AS pgmover_r%s', roots[k], k);
    c2 := c2 || format(' , pgmover_h . pgmover_r%s', k);
    ex := ex || format(' , pgmover_r%s', k);
  END LOOP;
  FOR k IN 1 .. cardinality(paths) LOOP                                     -- || 는 뒤 단계에서 오라클 NULL 규칙으로 바뀜
    c1 := c1 || format(' , %s || %s AS pgmover_t%s', seps[k], paths[k], k);
    c2 := c2 || format(' , pgmover_h . pgmover_t%s || %s || %s', k, seps[k], paths[k]);
    ex := ex || format(' , pgmover_t%s', k);
  END LOOP;
  cond := '( ' || array_to_string(con, ' ') || ' )';
  IF nocycle THEN                                                           -- 자기 조상과 같은 행은 자식으로 치지 않음
    c1 := c1 || format(' , ARRAY [ ( %s ) :: text ] AS pgmover_cyc', al);
    c2 := c2 || format(' , array_append ( pgmover_h . pgmover_cyc , ( %s ) :: text )', al);
    ex := ex || ' , pgmover_cyc';
    cond := cond || format(' AND ( %s ) :: text <> ALL ( pgmover_h . pgmover_cyc )', al);
  END IF;
  u := array_to_string(src, ' ');
  q := format('( WITH RECURSIVE pgmover_h AS ( SELECT %s FROM %s %s UNION ALL SELECT %s FROM ( SELECT %s FROM pgmover_h ) AS pgmover_h INNER JOIN %s ON %s ) SELECT pgmover_h . * %s FROM pgmover_h ) AS %s',
              c1, u, CASE WHEN cardinality(startc) > 0 THEN 'WHERE ' || array_to_string(startc, ' ') ELSE '' END,
              c2, ex, u, cond,
              CASE WHEN leaf THEN format(', CASE WHEN EXISTS ( SELECT 1 FROM %s WHERE %s ) THEN 0 ELSE 1 END AS pgmover_leaf', u, cond) ELSE '' END, al);

  agg := upper(sel[1]) IN ('DISTINCT', 'UNIQUE')
         OR EXISTS (SELECT FROM unnest(sel) WITH ORDINALITY s(v, n)
                     WHERE upper(v) IN ('COUNT', 'SUM', 'MIN', 'MAX', 'AVG', 'LISTAGG', 'STDDEV', 'VARIANCE', 'MEDIAN', 'XMLAGG') AND sel[n + 1] = '(');
  RETURN t[: b] || sel || ARRAY['FROM'] || pgmover.ora_tok(q)
         || CASE WHEN cardinality(whr) > 0 THEN ARRAY['WHERE'] || whr ELSE '{}' END
         || CASE WHEN cardinality(tail) > 0 THEN tail
                 WHEN NOT setop AND NOT agg THEN ARRAY['ORDER', 'BY', al, '.', 'pgmover_ord'] ELSE '{}' END
         || coalesce(t[e + 1 :], '{}');
END $$;

-- FROM (서브쿼리) PIVOT / UNPIVOT -> 집계 + CASE / LATERAL VALUES
--   남는 컬럼이 GROUP BY 대상이라 서브쿼리에 컬럼이 나열돼 있어야 함 (테이블에 바로 PIVOT, SELECT * 는 안 바꿈)
CREATE FUNCTION pgmover.ora_pivot(t text[], i int) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  o     int;                                            -- 서브쿼리 여는 괄호
  c     int;                                            -- PIVOT 닫는 괄호
  p     int := i + 1;                                   -- PIVOT 여는 괄호
  k     record;
  cols  text[] := '{}';
  x     text;
  tk    text[];
  n     int;
  pf    int;
  pin   int;
  aggs  text[];
  af    text[] := '{}';  aa text[] := '{}';  an text[] := '{}';      -- 집계 함수 / 인자 / 이름
  forc  text;
  used  text[];
  keep  text[];
  outp  text := '';
  nulls boolean := false;
  lit   text;
  nm    text;
  g     int;
BEGIN
  IF t[i - 1] IS DISTINCT FROM ')' THEN RETURN t; END IF;
  o := pgmover.ora_open(t, i - 1);
  IF upper(t[o + 1]) <> 'SELECT' OR upper(coalesce(t[o - 1], '')) NOT IN ('FROM', ',', 'JOIN') THEN RETURN t; END IF;
  SELECT * INTO k FROM pgmover.ora_block(t, o + 1);
  IF k.p_from IS NULL THEN RETURN t; END IF;
  n := o + 2;
  IF upper(t[n]) IN ('DISTINCT', 'UNIQUE', 'ALL') THEN n := n + 1; END IF;
  FOREACH x IN ARRAY pgmover.ora_parts(t, n, k.p_from - 1, ',') LOOP
    tk := pgmover.ora_tok(x);
    x := tk[cardinality(tk)];
    IF NOT pgmover.ora_word(x) OR upper(x) = 'END' THEN RETURN t; END IF;
    cols := cols || x;
  END LOOP;

  IF upper(t[i]) = 'UNPIVOT' AND upper(t[p]) IN ('INCLUDE', 'EXCLUDE') THEN nulls := upper(t[p]) = 'INCLUDE'; p := p + 2; END IF;
  IF t[p] IS DISTINCT FROM '(' THEN RETURN t; END IF;                       -- PIVOT XML 등
  c := pgmover.ora_close(t, p);
  n := 0;
  FOR g IN p + 1 .. c - 1 LOOP
    IF t[g] = '(' THEN n := n + 1; ELSIF t[g] = ')' THEN n := n - 1;
    ELSIF n = 0 AND upper(t[g]) = 'FOR' THEN pf := g;
    ELSIF n = 0 AND upper(t[g]) = 'IN' AND pf IS NOT NULL AND pin IS NULL THEN pin := g; END IF;
  END LOOP;
  IF pf IS NULL OR pin IS DISTINCT FROM pf + 2 OR t[pin + 1] <> '(' OR pgmover.ora_close(t, pin + 1) <> c - 1
     OR upper(t[pin + 2]) IN ('SELECT', 'ANY') THEN RETURN t; END IF;       -- 여러 컬럼 FOR (a, b) 포함
  forc := t[pf + 1];

  IF upper(t[i]) = 'PIVOT' THEN
    FOREACH x IN ARRAY pgmover.ora_parts(t, p + 1, pf - 1, ',') LOOP
      tk := pgmover.ora_tok(x);
      IF upper(tk[1]) NOT IN ('SUM', 'MAX', 'MIN', 'AVG', 'COUNT') OR tk[2] <> '(' OR upper(tk[3]) IN ('DISTINCT', 'UNIQUE') THEN RETURN t; END IF;
      g := pgmover.ora_close(tk, 2);
      n := cardinality(tk);
      IF n - g > 2 OR (n - g = 2 AND upper(tk[g + 1]) <> 'AS') THEN RETURN t; END IF;
      af := af || upper(tk[1]);
      aa := aa || array_to_string(tk[3 : g - 1], ' ');
      an := array_append(an, CASE WHEN n > g THEN tk[n] END);
    END LOOP;
    used := ARRAY[lower(btrim(forc, '"'))] || ARRAY(SELECT lower(btrim(v, '"')) FROM unnest(aa) a, unnest(pgmover.ora_tok(a)) v);
    keep := ARRAY(SELECT v FROM unnest(cols) WITH ORDINALITY u(v, z) WHERE lower(btrim(v, '"')) <> ALL (used) ORDER BY z);
    IF NOT (lower(btrim(forc, '"')) = ANY (ARRAY(SELECT lower(btrim(v, '"')) FROM unnest(cols) v))) THEN RETURN t; END IF;
    FOREACH x IN ARRAY pgmover.ora_parts(t, pin + 2, c - 2, ',') LOOP
      tk := pgmover.ora_tok(x);
      n := cardinality(tk);
      nm := NULL;
      IF n > 1 AND pgmover.ora_word(tk[n]) THEN nm := tk[n]; tk := tk[: n - 1]; IF upper(tk[n - 1]) = 'AS' THEN tk := tk[: n - 2]; END IF; END IF;
      lit := array_to_string(tk, ' ');
      IF lit !~ '^(''.*''|[-+]? ?[0-9.]+)$' THEN RETURN t; END IF;
      FOR g IN 1 .. cardinality(af) LOOP
        IF (nm LIKE '"%' OR an[g] LIKE '"%') AND an[g] IS NOT NULL THEN RETURN t; END IF;
        outp := outp || format(' , %s ( CASE WHEN %s = %s THEN %s END ) AS %s', af[g], forc, lit, CASE WHEN aa[g] = '*' THEN '1' ELSE aa[g] END,
                  CASE WHEN nm IS NOT NULL THEN nm || coalesce('_' || an[g], '') ELSE '"' || replace(lit || coalesce('_' || an[g], ''), '"', '') || '"' END);
      END LOOP;
    END LOOP;
    x := format('( SELECT %s FROM %s AS pgmover_pv %s )', ltrim(array_to_string(keep, ' , ') || outp, ' ,'), array_to_string(t[o : i - 1], ' '),
                CASE WHEN cardinality(keep) > 0 THEN 'GROUP BY ' || array_to_string(keep, ' , ') ELSE '' END);
  ELSE
    IF pf <> p + 2 THEN RETURN t; END IF;                                   -- 값 컬럼이 여러 개인 UNPIVOT
    used := '{}';
    FOREACH x IN ARRAY pgmover.ora_parts(t, pin + 2, c - 2, ',') LOOP
      tk := pgmover.ora_tok(x);
      IF NOT pgmover.ora_word(tk[1]) OR cardinality(tk) NOT IN (1, 3) OR (cardinality(tk) = 3 AND upper(tk[2]) <> 'AS') THEN RETURN t; END IF;
      used := used || lower(btrim(tk[1], '"'));
      outp := outp || format(' , ( %s , %s )', coalesce(tk[3], quote_literal(CASE WHEN tk[1] LIKE '"%' THEN btrim(tk[1], '"') ELSE upper(tk[1]) END)), tk[1]);
    END LOOP;
    keep := ARRAY(SELECT v FROM unnest(cols) WITH ORDINALITY u(v, z) WHERE lower(btrim(v, '"')) <> ALL (used) ORDER BY z);
    x := format('( SELECT %s FROM %s AS pgmover_pv CROSS JOIN LATERAL ( VALUES %s ) AS pgmover_uv ( %s , %s ) %s )',
                array_to_string(keep || forc || t[p + 1], ' , '), array_to_string(t[o : i - 1], ' '), ltrim(outp, ' ,'), forc, t[p + 1],
                CASE WHEN nulls THEN '' ELSE format('WHERE pgmover_uv . %s IS NOT NULL', t[p + 1]) END);
  END IF;
  RETURN t[: o - 1] || pgmover.ora_tok(x) || coalesce(t[c + 1 :], '{}');
END $$;

-- 전체 변환. ctx: view / expr / index
CREATE FUNCTION pgmover.ora_conv(s text, ctx text, ty jsonb DEFAULT '{}', sch text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  t  text[];
  i  int;
  j  int;
  c  int;
  a  text[];
  r  text;
  l  int;
  e  int;
  kl text;
  kr text;
  n  int := 0;
  x  text;
  y  text;
BEGIN
  IF s IS NULL THEN RETURN NULL; END IF;
  t := pgmover.ora_tok(s);
  ty := ty || '{"pgmover_lv":"int"}';                                                         -- LEVEL

  -- 1. 단순 치환
  FOR i IN 1 .. coalesce(cardinality(t), 0) LOOP
    IF ctx = 'view' AND t[i] = '''''' THEN t[i] := 'NULL';                                   -- 오라클의 '' 는 NULL
    ELSIF upper(t[i]) = 'DATE' AND t[i + 1] LIKE '''%' THEN t[i] := 'TIMESTAMP';             -- DATE 는 시분초가 있는 타입
    ELSIF upper(t[i]) = 'UNIQUE' AND upper(t[i - 1]) = 'SELECT' THEN t[i] := 'DISTINCT';
    END IF;
  END LOOP;

  -- 2. 조회 블록: PIVOT, CONNECT BY, (+), ROWNUM (안쪽부터)
  IF ctx = 'view' THEN
    FOR i IN REVERSE cardinality(t) .. 1 LOOP
      IF upper(t[i]) IN ('PIVOT', 'UNPIVOT') THEN t := pgmover.ora_pivot(t, i); END IF;
    END LOOP;
    FOR i IN REVERSE cardinality(t) .. 1 LOOP
      IF upper(t[i]) = 'SELECT' THEN
        t := pgmover.ora_connect_by(t, i);
        t := pgmover.ora_outer_join(t, i);
        t := pgmover.ora_rownum(t, i);
      END IF;
    END LOOP;
  END IF;

  -- 3. 함수 (안쪽부터)
  FOR i IN REVERSE cardinality(t) .. 1 LOOP
    CONTINUE WHEN t[i + 1] IS DISTINCT FROM '(' OR NOT pgmover.ora_word(t[i]) OR t[i - 1] = '.' OR t[i] LIKE '"%';
    c := pgmover.ora_close(t, i + 1);
    a := pgmover.ora_args(t, i + 1, c);
    IF upper(t[i]) = 'LISTAGG' THEN
      CONTINUE WHEN upper(coalesce(t[c + 1], '')) <> 'WITHIN' OR t[c + 3] IS DISTINCT FROM '(';
      e := pgmover.ora_close(t, c + 3);
      CONTINUE WHEN upper(coalesce(t[e + 1], '')) = 'OVER';
      x := regexp_replace(a[1], '^DISTINCT ', '', 'i');
      y := regexp_replace(coalesce(a[2], 'NULL'), ' ON OVERFLOW .*$', '', 'i');
      r := format('string_agg ( %s%s , %s %s )', CASE WHEN x <> a[1] THEN 'DISTINCT ' ELSE '' END,
                  pgmover.ora_as_text(x, ty), y, array_to_string(t[c + 4 : e - 1], ' '));
      c := e;
    ELSE
      r := pgmover.ora_fn(upper(t[i]), a, ty, ctx, sch);
    END IF;
    IF r IS NOT NULL THEN t := t[: i - 1] || pgmover.ora_tok(r) || coalesce(t[c + 1 :], '{}'); END IF;
  END LOOP;

  -- 4. 나눗셈: 오라클 1/2 = 0.5, PostgreSQL 정수끼리는 0
  i := 1;
  WHILE i <= cardinality(t) LOOP
    IF t[i] = '/' AND pgmover.ora_opend(t[i - 1]) THEN
      e := pgmover.ora_rprim(t, i + 1);
      IF NOT (t[i + 1] ~ '\.' OR (t[e - 1] = '::' AND t[e] = 'numeric')) THEN
        t := t[: i] || ARRAY['('] || t[i + 1 : e] || ARRAY[')', '::', 'numeric'] || coalesce(t[e + 1 :], '{}');
      END IF;
    END IF;
    i := i + 1;
  END LOOP;

  -- 5. 날짜 +- 숫자, 날짜 - 날짜 (왼쪽부터)
  i := 1;
  WHILE i <= cardinality(t) LOOP
    IF t[i] IN ('+', '-') AND pgmover.ora_opend(t[i - 1]) AND t[i + 1] IS NOT NULL THEN
      l := pgmover.ora_lterm(t, i - 1);
      e := pgmover.ora_rterm(t, i + 1);
      x := array_to_string(t[l : i - 1], ' ');
      y := array_to_string(t[i + 1 : e], ' ');
      kl := pgmover.ora_kind(x, ty);
      kr := pgmover.ora_kind(y, ty);
      r := NULL;
      IF kl = 'date' AND kr = 'date' AND t[i] = '-' THEN
        r := format('( extract ( epoch FROM %s - %s ) / 86400.0 )', x, y);
      ELSIF kl = 'date' AND y !~* 'interval' AND coalesce(kr, 'num') IN ('int', 'dec', 'num')
            AND (kr IS NOT NULL OR y ~ '^\(? ?[0-9.]') THEN
        r := format('( ( %s %s ( %s ) * interval ''1 day'' ) :: timestamp ( 0 ) )', x, t[i], y);
      ELSIF kr = 'date' AND kl IN ('int', 'dec') AND t[i] = '+' THEN
        r := format('( ( %s + ( %s ) * interval ''1 day'' ) :: timestamp ( 0 ) )', y, x);
      END IF;
      IF r IS NOT NULL THEN
        a := pgmover.ora_tok(r);
        t := t[: l - 1] || a || coalesce(t[e + 1 :], '{}');
        i := l + cardinality(a) - 1;
      END IF;
    END IF;
    i := i + 1;
  END LOOP;

  -- 6. || : 오라클은 NULL 을 빈 문자열로 봄
  i := 1;
  WHILE i <= cardinality(t) LOOP
    IF t[i] = '||' AND pgmover.ora_opend(t[i - 1]) THEN
      l := pgmover.ora_lterm(t, i - 1);
      IF t[l - 1] IN ('+', '-') THEN i := i + 1; CONTINUE; END IF;
      a := ARRAY[array_to_string(t[l : i - 1], ' ')];
      e := i - 1;
      WHILE t[e + 1] = '||' LOOP
        j := e + 2;
        e := pgmover.ora_rterm(t, j);
        a := a || array_to_string(t[j : e], ' ');
      END LOOP;
      SELECT string_agg(CASE WHEN v LIKE '''%' THEN v
                             WHEN ctx = 'view' THEN pgmover.ora_as_text(v, ty)
                             ELSE format('coalesce ( %s , '''' )', pgmover.ora_as_text(v, ty)) END,
                        CASE WHEN ctx = 'view' THEN ' , ' ELSE ' || ' END ORDER BY o)
        INTO r FROM unnest(a) WITH ORDINALITY u(v, o);
      r := CASE WHEN ctx = 'view' THEN format('nullif ( concat ( %s ) , '''' )', r) ELSE format('nullif ( %s , '''' )', r) END;
      a := pgmover.ora_tok(r);
      t := t[: l - 1] || a || coalesce(t[e + 1 :], '{}');
      i := l + cardinality(a) - 1;
    END IF;
    i := i + 1;
  END LOOP;

  -- 7. FROM (SELECT ...) 에 별칭이 없으면 붙임 (PostgreSQL 15 이하는 필수)
  IF ctx = 'view' THEN
    i := 1;
    WHILE i <= cardinality(t) LOOP
      IF t[i] = '(' AND upper(t[i + 1]) IN ('SELECT', 'WITH') AND upper(coalesce(t[i - 1], '')) IN ('FROM', 'JOIN') THEN
        c := pgmover.ora_close(t, i);
        IF NOT pgmover.ora_word(coalesce(t[c + 1], ')')) AND upper(coalesce(t[c + 1], '')) NOT IN ('AS', 'PIVOT', 'UNPIVOT', 'MODEL') THEN
          n := n + 1;
          t := t[: c] || ARRAY['AS', 'pgmover_sq' || n] || coalesce(t[c + 1 :], '{}');
        END IF;
      END IF;
      i := i + 1;
    END LOOP;
  END IF;
  RETURN pgmover.ora_untok(t);
END $$;

-- 변환 중 문제가 생기면 원문 그대로 (생성 단계에서 실패 -> 수동 가이드)
CREATE FUNCTION pgmover.ora_sql(s text, ctx text, sch text DEFAULT NULL) RETURNS text LANGUAGE plpgsql STABLE AS $$
BEGIN
  RETURN pgmover.ora_conv(s, ctx, coalesce((SELECT types FROM pgmover.oc_coltypes), '{}'), sch);
EXCEPTION WHEN OTHERS THEN RETURN s;
END $$;

-- default 값: NULL/빈값은 없음으로, 나머지는 변환해서 생성 시도 (실패하면 리포트에 가이드)
CREATE FUNCTION pgmover.ora_default(d text, p_owner text) RETURNS text
LANGUAGE sql STABLE AS $$
SELECT CASE
  WHEN d IS NULL OR btrim(d) = '' OR upper(btrim(d)) = 'NULL' THEN NULL
  WHEN btrim(d) = ''''''                           THEN NULL   -- 오라클의 '' 는 NULL
  ELSE pgmover.ora_sql(pgmover.ora_expr(btrim(d), p_owner), 'expr') END
$$;

-- 뷰 원문 -> PostgreSQL
CREATE FUNCTION pgmover.ora_view_text(s text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
BEGIN
  s := pgmover.ora_expr(s);
  s := pgmover.ora_outside(s, '\s+from\s+(sys\s*\.\s*)?dual\M', '', 'gi');
  s := pgmover.ora_outside(s, '\mminus\M', 'EXCEPT', 'gi');
  s := pgmover.ora_outside(s, '\s+with\s+read\s+only(\s+constraint\s+"?[\w$#]+"?)?\s*$', '', 'i');
  s := pgmover.ora_outside(s, '(\s+with\s+check\s+option)\s+constraint\s+"?[\w$#]+"?\s*$', '\1', 'i');
  RETURN pgmover.ora_sql(btrim(s), 'view');
END $$;

-- ---------------------------------------------------------------------
-- 파티션 HIGH_VALUE 변환
-- ---------------------------------------------------------------------
-- 최상위 콤마로 나누기 (괄호/따옴표 안 콤마는 무시)
CREATE FUNCTION pgmover.ora_split(s text) RETURNS text[]
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  res   text[] := '{}';
  cur   text := '';
  depth int := 0;
  inq   boolean := false;
  ch    text;
  i     int;
BEGIN
  IF s IS NULL THEN RETURN NULL; END IF;
  FOR i IN 1 .. length(s) LOOP
    ch := substr(s, i, 1);
    IF ch = '''' THEN inq := NOT inq;
    ELSIF NOT inq AND ch = '(' THEN depth := depth + 1;
    ELSIF NOT inq AND ch = ')' THEN depth := depth - 1;
    END IF;
    IF ch = ',' AND NOT inq AND depth = 0 THEN
      res := res || btrim(cur); cur := '';
    ELSE
      cur := cur || ch;
    END IF;
  END LOOP;
  RETURN res || btrim(cur);
END $$;

-- 값 하나 -> PostgreSQL 리터럴 (NULL = 변환 불가)
CREATE FUNCTION pgmover.ora_lit(e text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  v text;
BEGIN
  e := btrim(e);
  IF upper(e) IN ('MAXVALUE', 'NULL', 'DEFAULT') THEN RETURN upper(e); END IF;
  IF e ~ '^[-+]?\d+(\.\d+)?([eE][-+]?\d+)?$' THEN RETURN e; END IF;
  IF e ~ '^''([^'']|'''')*''$' THEN RETURN e; END IF;
  -- TO_DATE(' 2020-01-01 00:00:00', 'SYYYY-MM-DD HH24:MI:SS', 'NLS_CALENDAR=GREGORIAN')
  -- TIMESTAMP' 2020-01-01 00:00:00' / TO_TIMESTAMP(...) / TO_TIMESTAMP_TZ(...)
  v := coalesce(substring(e FROM '^(?:TO_DATE|TO_TIMESTAMP|TO_TIMESTAMP_TZ)\s*\(\s*''([^'']*)'''),
                substring(e FROM '^TIMESTAMP\s*''([^'']*)''$'));
  IF v IS NOT NULL AND btrim(v) !~ '^-' THEN RETURN quote_literal(btrim(v)); END IF;
  RETURN NULL;
END $$;

-- RANGE / LIST 경계 -> FOR VALUES 절 (NULL = 변환 불가)
CREATE FUNCTION pgmover.ora_bound(p_type text, p_hv text, p_prev text, p_ncols int) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  hi text[];
  lo text[];
BEGIN
  IF p_type = 'LIST' THEN
    IF upper(btrim(p_hv)) = 'DEFAULT' THEN RETURN 'DEFAULT'; END IF;
    IF btrim(p_hv) LIKE '(%' THEN RETURN NULL; END IF;           -- 다중 컬럼 LIST: PostgreSQL 미지원
    SELECT array_agg(pgmover.ora_lit(x)) INTO hi FROM unnest(pgmover.ora_split(p_hv)) x;
    IF array_position(hi, NULL) IS NOT NULL OR 'MAXVALUE' = ANY (hi) THEN RETURN NULL; END IF;
    RETURN 'FOR VALUES IN (' || array_to_string(hi, ', ') || ')';
  ELSIF p_type = 'RANGE' THEN
    SELECT array_agg(pgmover.ora_lit(x)) INTO hi FROM unnest(pgmover.ora_split(p_hv)) x;
    IF p_prev IS NULL THEN
      lo := array_fill('MINVALUE'::text, ARRAY[p_ncols]);
    ELSE
      SELECT array_agg(pgmover.ora_lit(x)) INTO lo FROM unnest(pgmover.ora_split(p_prev)) x;
    END IF;
    IF array_position(hi, NULL) IS NOT NULL OR array_position(lo, NULL) IS NOT NULL
       OR cardinality(hi) <> p_ncols OR cardinality(lo) <> p_ncols
       OR 'NULL' = ANY (hi) OR 'NULL' = ANY (lo) THEN RETURN NULL; END IF;
    RETURN 'FOR VALUES FROM (' || array_to_string(lo, ', ') || ') TO (' || array_to_string(hi, ', ') || ')';
  END IF;
  RETURN NULL;
END $$;

-- ---------------------------------------------------------------------
-- 카탈로그용 foreign table 생성 (@D@ -> all/dba, @S@ -> 'HR','SCOTT')
-- ---------------------------------------------------------------------
CREATE FUNCTION pgmover.ora_schema_list() RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
  v text;
BEGIN
  SELECT string_agg(quote_literal(btrim(s)), ',') INTO v
    FROM unnest(string_to_array(pgmover.cfg('schemas', ''), ',')) s WHERE btrim(s) <> '';
  IF v IS NULL THEN PERFORM pgmover.fail(2004, 'SRC_SCHEMAS 가 비어 있음', 'SRC_SCHEMAS is empty'); END IF;
  IF EXISTS (SELECT FROM unnest(string_to_array(pgmover.cfg('schemas', ''), ',')) s
              WHERE btrim(s) <> '' AND btrim(s) !~ '^[A-Za-z0-9_$#]+$') THEN
    PERFORM pgmover.fail(2004, format('SRC_SCHEMAS 에 허용되지 않는 문자가 있음: %s', pgmover.cfg('schemas')), format('SRC_SCHEMAS contains characters that are not allowed: %s', pgmover.cfg('schemas')));
  END IF;
  RETURN v;
END $$;

CREATE PROCEDURE pgmover.ora_ft(p_name text, p_cols text, p_query text, p_max_long int DEFAULT 32767) LANGUAGE plpgsql AS $$
DECLARE
  d text := lower(pgmover.cfg('ora_dict', 'all'));
BEGIN
  IF d NOT IN ('all', 'dba') THEN PERFORM pgmover.fail(2004, 'ORA_DICT 는 all 또는 dba', 'ORA_DICT must be all or dba'); END IF;
  EXECUTE format('DROP FOREIGN TABLE IF EXISTS pgmover.%I', p_name);
  EXECUTE format('CREATE FOREIGN TABLE pgmover.%I (%s) SERVER pgmover_src OPTIONS (table %L, max_long %L, readonly ''true'')',
                 p_name, p_cols,
                 '(' || replace(replace(p_query, '@D@', d), '@S@', pgmover.ora_schema_list()) || ')',
                 p_max_long::text);
END $$;

-- 소스 DB 문자셋 (예: AL32UTF8, KO16MSWIN949)
CREATE FUNCTION pgmover.ora_charset() RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  v text;
BEGIN
  CALL pgmover.ora_ft('ora_charset_q', 'cs text', 'SELECT value AS cs FROM nls_database_parameters WHERE parameter = ''NLS_CHARACTERSET''');
  SELECT cs INTO v FROM pgmover.ora_charset_q;
  RETURN v;
END $$;

-- 일관 읽기용 SCN (ORA_USE_SCN=on 일 때만). 한 번 구하면 config 에 고정
CREATE FUNCTION pgmover.ora_scn() RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  v text;
BEGIN
  IF pgmover.cfg('ora_use_scn', 'off') <> 'on' THEN RETURN NULL; END IF;
  v := pgmover.cfg('ora_scn');
  IF v IS NULL THEN
    CALL pgmover.ora_ft('ora_scn_q', 'scn numeric', 'SELECT timestamp_to_scn(systimestamp) AS scn FROM dual');
    SELECT scn::text INTO v FROM pgmover.ora_scn_q;
    INSERT INTO pgmover.config VALUES ('ora_scn', v)
    ON CONFLICT (key) DO UPDATE SET value = excluded.value;
  END IF;
  IF v !~ '^\d+$' THEN PERFORM pgmover.fail(2004, format('SCN 값이 이상함: %s', v), format('invalid SCN: %s', v)); END IF;
  RETURN v;
END $$;

-- 소스 테이블 FROM 절 ("OWNER"."TABLE" [AS OF SCN n])
CREATE FUNCTION pgmover.ora_from(p_table int) RETURNS text LANGUAGE sql AS $$
SELECT pgmover.ora_q(src_schema) || '.' || pgmover.ora_q(src_table)
       || coalesce(' AS OF SCN ' || pgmover.ora_scn(), '')
  FROM pgmover.tables WHERE id = p_table
$$;

-- 소스 DB 에서 집계 쿼리를 직접 실행 (oracle_fdw 는 집계를 push down 하지 않음)
CREATE FUNCTION pgmover.ora_scalar3(p_query text, OUT a numeric, OUT b numeric, OUT c numeric)
LANGUAGE plpgsql AS $$
DECLARE
  n text := 'q_' || pg_backend_pid();
BEGIN
  EXECUTE format('DROP FOREIGN TABLE IF EXISTS pgmover_stage.%I', n);
  EXECUTE format('CREATE FOREIGN TABLE pgmover_stage.%I (a numeric, b numeric, c numeric) SERVER pgmover_src OPTIONS (table %L, readonly ''true'')',
                 n, '(' || p_query || ')');
  EXECUTE format('SELECT a, b, c FROM pgmover_stage.%I', n) INTO a, b, c;
  EXECUTE format('DROP FOREIGN TABLE pgmover_stage.%I', n);
END $$;

CREATE FUNCTION pgmover.ora_src_col(p_table int, p_tgt_col text) RETURNS text
LANGUAGE sql STABLE AS
$$ SELECT pgmover.ora_q(src_col) FROM pgmover.columns WHERE table_id = p_table AND tgt_col = p_tgt_col $$;

-- 분할 컬럼 식 (오라클 쪽). time 은 epoch 초 (초 미만은 버림 -> 경계 계산용이라 상관없음)
CREATE FUNCTION pgmover.ora_split_expr(p_table int, p_col text, p_kind text) RETURNS text
LANGUAGE sql STABLE AS $$
SELECT CASE
  WHEN p_kind IS DISTINCT FROM 'time' THEN pgmover.ora_src_col(p_table, p_col)
  WHEN c.tgt_type ~ '^timestamptz'
    THEN format('((CAST(SYS_EXTRACT_UTC(%s) AS DATE) - DATE ''1970-01-01'') * 86400)', pgmover.ora_src_col(p_table, p_col))
  ELSE format('((CAST(%s AS DATE) - DATE ''1970-01-01'') * 86400)', pgmover.ora_src_col(p_table, p_col)) END
  FROM pgmover.columns c WHERE c.table_id = p_table AND c.tgt_col = p_col
$$;

-- 경계값 리터럴 (오라클 쪽). pgmover.cond 의 PG 쪽 조건과 같은 시각을 가리켜야 함
--   DATE(-> timestamp(0)) 컬럼은 TO_DATE (TIMESTAMP 리터럴과 비교하면 DATE 컬럼이 변환돼서 인덱스를 못 탐)
--   DATE 값은 초 단위라 col >= x  ==  col >= ceil(x)
--   오라클이 (DATE - DATE) * 86400 으로 구한 값에는 1710067200.0000000001 같은 끝자리 오차가 있음
--     -> PG 쪽 조건과 똑같이 마이크로초로 맞춘 뒤에 올림 (그냥 ceil 하면 1초 뒤로 밀려 경계 행이 옆 청크로 감)
CREATE FUNCTION pgmover.ora_bound_lit(p_table int, p_col text, p_kind text, p_v numeric) RETURNS text
LANGUAGE sql STABLE AS $$
SELECT CASE
  WHEN p_kind = 'text' THEN pgmover.bound_lit(p_v, p_kind)                    -- 경계값에 따옴표/역슬래시는 없음
  WHEN p_kind IS DISTINCT FROM 'time' THEN p_v::text
  WHEN c.tgt_type ~ '^timestamptz'
    THEN format('TIMESTAMP ''%s +00:00''', to_char(pgmover.epoch_ts(p_v), 'YYYY-MM-DD HH24:MI:SS.US'))
  WHEN c.tgt_type ~ '^timestamp\(0\)'
    THEN format('TO_DATE(''%s'', ''YYYY-MM-DD HH24:MI:SS'')', to_char(date_trunc('second', pgmover.epoch_ts(p_v) + interval '0.999999 second'), 'YYYY-MM-DD HH24:MI:SS'))
  ELSE format('TIMESTAMP ''%s''', to_char(pgmover.epoch_ts(p_v), 'YYYY-MM-DD HH24:MI:SS.US')) END
  FROM pgmover.columns c WHERE c.table_id = p_table AND c.tgt_col = p_col
$$;

-- pgmover.cond 의 오라클 버전 (소스에서 직접 count 할 때)
CREATE FUNCTION pgmover.ora_cond(p_table int, p_col text, p_lo numeric, p_hi numeric, p_kind text) RETURNS text
LANGUAGE sql STABLE AS $$
SELECT coalesce(nullif(concat_ws(' AND ',
  CASE WHEN c IS NOT NULL AND p_lo IS NOT NULL THEN format('%s >= %s', c, pgmover.ora_bound_lit(p_table, p_col, p_kind, p_lo)) END,
  CASE WHEN c IS NOT NULL AND p_hi IS NOT NULL THEN
       CASE WHEN p_kind IS NOT NULL AND p_lo IS NULL
            THEN format('(%s < %s OR %s IS NULL)', c, pgmover.ora_bound_lit(p_table, p_col, p_kind, p_hi), c)
            ELSE format('%s < %s', c, pgmover.ora_bound_lit(p_table, p_col, p_kind, p_hi)) END END), ''), '1 = 1')
  FROM (SELECT pgmover.ora_src_col(p_table, p_col) AS c) x
$$;

CREATE FUNCTION pgmover.src_oracle_stats(p_table int, p_pk text, p_from numeric DEFAULT NULL, p_kind text DEFAULT NULL,
                                       OUT lo numeric, OUT hi numeric, OUT cnt bigint)
LANGUAGE plpgsql AS $$
DECLARE
  e text := pgmover.ora_split_expr(p_table, p_pk, p_kind);
BEGIN
  SELECT a, b, s.c::bigint INTO lo, hi, cnt
    FROM pgmover.ora_scalar3(format('SELECT MIN(%s) AS a, MAX(%s) AS b, COUNT(*) AS c FROM %s WHERE %s', e, e, pgmover.ora_from(p_table),
                                  CASE WHEN p_from IS NULL THEN '1 = 1'
                                       ELSE pgmover.ora_cond(p_table, p_pk, p_from, NULL, p_kind) END)) s;
END $$;

CREATE FUNCTION pgmover.src_oracle_count(p_table int, p_pk text, p_lo numeric, p_hi numeric, p_kind text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
  r bigint;
BEGIN
  SELECT a::bigint INTO r
    FROM pgmover.ora_scalar3(format('SELECT COUNT(*) AS a, 0 AS b, 0 AS c FROM %s WHERE %s', pgmover.ora_from(p_table),
                                  CASE WHEN p_pk IS NULL THEN '1 = 1'
                                       ELSE pgmover.ora_cond(p_table, p_pk, p_lo, p_hi, p_kind) END));
  RETURN r;
END $$;

-- 분위수 경계: 오라클에서 NTILE 로 계산해 경계값만 가져옴 (분할 컬럼 1회 정렬 스캔)
--   ORA_USE_SCN 이면 같은 SCN 기준. n 개 버킷 시작값 중 첫 번째를 뺀 값들. NULL 은 제외(첫 청크에 들어감)
CREATE FUNCTION pgmover.src_oracle_bounds(p_table int, p_pk text, p_n int, p_kind text DEFAULT NULL) RETURNS numeric[]
LANGUAGE plpgsql AS $$
DECLARE
  c   text := pgmover.ora_src_col(p_table, p_pk);
  e   text := pgmover.ora_split_expr(p_table, p_pk, p_kind);
  nm  text := 'qb_' || pg_backend_pid();
  q   text;
  r   numeric[];
BEGIN
  q := format('SELECT MIN(v) AS b FROM (SELECT %1$s AS v, NTILE(%2$s) OVER (ORDER BY %3$s) AS t FROM %4$s WHERE %3$s IS NOT NULL) GROUP BY t',
              e, p_n, c, pgmover.ora_from(p_table));
  EXECUTE format('DROP FOREIGN TABLE IF EXISTS pgmover_stage.%I', nm);
  EXECUTE format('CREATE FOREIGN TABLE pgmover_stage.%I (b numeric) SERVER pgmover_src OPTIONS (table %L, readonly ''true'')',
                 nm, '(' || q || ')');
  EXECUTE format('SELECT array_agg(DISTINCT b ORDER BY b) FROM pgmover_stage.%I', nm) INTO r;
  EXECUTE format('DROP FOREIGN TABLE pgmover_stage.%I', nm);
  RETURN r[2:];
END $$;

-- 문자 PK 분위수 경계. 비교가 바이트 순서(NLS_COMP=BINARY, 오라클 기본)일 때만
CREATE FUNCTION pgmover.src_oracle_tbounds(p_table int, p_col text, p_n int) RETURNS text[] LANGUAGE plpgsql AS $$
DECLARE
  nm text := 'tb_' || pg_backend_pid();
  c  text := pgmover.ora_src_col(p_table, p_col);
  r  text[];
BEGIN
  EXECUTE format('DROP FOREIGN TABLE IF EXISTS pgmover_stage.%I', nm);
  EXECUTE format('CREATE FOREIGN TABLE pgmover_stage.%I (b varchar(4000)) SERVER pgmover_src OPTIONS (table %L, readonly ''true'')', nm,
                 '(SELECT value AS b FROM nls_session_parameters WHERE parameter = ''NLS_COMP'')');
  EXECUTE format('SELECT array_agg(b) FROM pgmover_stage.%I', nm) INTO r;
  EXECUTE format('DROP FOREIGN TABLE pgmover_stage.%I', nm);
  IF r[1] IS DISTINCT FROM 'BINARY' THEN RAISE EXCEPTION 'NLS_COMP=% (BINARY 가 아니면 문자 범위로 나누지 않음)', r[1]; END IF;
  EXECUTE format('CREATE FOREIGN TABLE pgmover_stage.%I (b varchar(4000)) SERVER pgmover_src OPTIONS (table %L, readonly ''true'')', nm,
                 format('(SELECT MIN(v) AS b FROM (SELECT %1$s AS v, NTILE(%2$s) OVER (ORDER BY %1$s) AS t FROM %3$s WHERE %1$s IS NOT NULL) GROUP BY t)',
                        c, p_n, pgmover.ora_from(p_table)));
  EXECUTE format('SELECT array_agg(DISTINCT b ORDER BY b) FROM (SELECT b COLLATE "C" AS b FROM pgmover_stage.%I) x', nm) INTO r;
  EXECUTE format('DROP FOREIGN TABLE pgmover_stage.%I', nm);
  RETURN r[2:];
END $$;

-- stage foreign table DDL (컬럼은 column_id 순서 = oracle_fdw 매칭 순서)
--   p_name / p_where 를 주면 그 조건을 오라클 쿼리 안에 넣은 청크 전용 테이블
CREATE FUNCTION pgmover.ora_stage_sql(p_table int, p_name text, p_where text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  t       pgmover.tables;
  v_strip boolean := pgmover.cfg('ora_strip_zeros', 'off') = 'on';
  v_scn   text    := pgmover.ora_scn();
  v_cols  text;
  v_opts  text;
BEGIN
  SELECT * INTO t FROM pgmover.tables WHERE id = p_table;
  SELECT string_agg(format('%I %s%s', tgt_col, tgt_type,
           CASE WHEN v_strip AND tgt_type ~ '^(varchar|char|text)' THEN ' OPTIONS (strip_zeros ''true'')' ELSE '' END),
           ', ' ORDER BY pos)
    INTO v_cols FROM pgmover.columns WHERE table_id = p_table;

  IF v_scn IS NULL AND p_where IS NULL THEN
    v_opts := format('schema %L, table %L', t.src_schema, t.src_table);
  ELSE
    v_opts := format('table %L', format('(SELECT %s FROM %s%s)',
                (SELECT string_agg(pgmover.ora_q(src_col), ', ' ORDER BY pos) FROM pgmover.columns WHERE table_id = p_table),
                pgmover.ora_from(p_table), coalesce(' WHERE ' || p_where, '')));
  END IF;
  v_opts := v_opts || format(', readonly ''true'', prefetch %L, max_long %L',
                             pgmover.cfg('ora_prefetch', '1000'), pgmover.cfg('ora_max_long', '32767'));
  IF pgmover.cfg('ora_lob_prefetch') IS NOT NULL THEN
    v_opts := v_opts || format(', lob_prefetch %L', pgmover.cfg('ora_lob_prefetch'));
  END IF;
  RETURN format('CREATE FOREIGN TABLE pgmover_stage.%I (%s) SERVER pgmover_src OPTIONS (%s)',
                p_name, v_cols, v_opts);
END $$;

CREATE FUNCTION pgmover.src_oracle_stage_sql(p_table int) RETURNS text
LANGUAGE sql AS $$ SELECT pgmover.ora_stage_sql(p_table, 't' || p_table, NULL) $$;

-- viewcheck: 오라클 뷰를 그대로 읽는 foreign table (이름 v<뷰 id>). 길이/정밀도 제한 없는 타입으로 받음
CREATE FUNCTION pgmover.src_oracle_view_sql(p_view int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
  v    pgmover.views;
  cols text;
  sel  text;
  bad  text;
  scn  text := pgmover.ora_scn();
BEGIN
  SELECT * INTO v FROM pgmover.views WHERE id = p_view;
  SELECT string_agg(format('%I %s', pgmover.tgt_name(c.column_name),
                           CASE WHEN ty ~ '^(varchar|char|text)' THEN 'text' WHEN ty ~ '^(smallint|integer|bigint|numeric)' THEN 'numeric' ELSE ty END),
                    ', ' ORDER BY c.column_id),
         string_agg(pgmover.ora_q(c.column_name), ', ' ORDER BY c.column_id),
         string_agg(c.column_name || ' ' || c.data_type, ', ') FILTER (WHERE ty IS NULL)
    INTO cols, sel, bad
    FROM (SELECT x.*, pgmover.ora_type(x.data_type, x.char_length::int, x.data_precision::int, x.data_scale::int) ty
            FROM pgmover.oc_columns x WHERE x.owner = v.src_schema AND x.table_name = v.src_view) c;
  IF bad IS NOT NULL OR cols IS NULL THEN RAISE EXCEPTION '비교할 수 없는 컬럼 타입: %', coalesce(bad, '컬럼 정보 없음'); END IF;
  RETURN format('CREATE FOREIGN TABLE pgmover_stage.%I (%s) SERVER pgmover_src OPTIONS (table %L, readonly ''true'', prefetch %L, max_long %L)',
                'v' || p_view, cols, format('(SELECT %s FROM %s.%s%s)', sel, pgmover.ora_q(v.src_schema), pgmover.ora_q(v.src_view),
                                            coalesce(' AS OF SCN ' || scn, '')),
                pgmover.cfg('ora_prefetch', '1000'), pgmover.cfg('ora_max_long', '32767'));
END $$;

-- 문자 PK 로 나눈 청크도 조건을 오라클 쿼리 안에 넣음 (oracle_fdw 가 문자 범위 조건을 소스로 보내는지에 기대지 않음)
-- DATE 컬럼으로 나눈 청크는 조건을 오라클 쿼리 안에 TO_DATE 로 직접 넣음
--   oracle_fdw 는 timestamp 조건을 CAST('..' AS TIMESTAMP) 로 보내는데, DATE 컬럼과 비교하면 오라클이 컬럼을 변환해서
--   인덱스와 파티션 프루닝을 못 씀 -> 청크마다 테이블 전체를 읽음 (실제 19c 에서 확인)
CREATE FUNCTION pgmover.src_oracle_chunk_sql(t pgmover.tasks) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  IF (t.lo IS NOT NULL OR t.hi IS NOT NULL)
     AND (t.split_kind = 'text' OR (t.split_kind = 'time' AND EXISTS (SELECT FROM pgmover.columns c
                  WHERE c.table_id = t.table_id AND c.tgt_col = t.pk_col AND c.src_type = 'DATE'))) THEN
    RETURN pgmover.ora_stage_sql(t.table_id, 'c' || t.id, pgmover.ora_cond(t.table_id, t.pk_col, t.lo, t.hi, t.split_kind));
  END IF;
  RETURN NULL;
END $$;

-- ---------------------------------------------------------------------
-- 카탈로그 수집: 오라클 딕셔너리 -> pgmover.ora_* (foreign) -> pgmover.oc_* (로컬 사본)
-- ---------------------------------------------------------------------
CREATE PROCEDURE pgmover.ora_fetch_catalog() LANGUAGE plpgsql AS $body$
DECLARE
  r record;
BEGIN
  CALL pgmover.ora_ft('ora_tables',
    'owner text, table_name text, num_rows numeric, partitioned text, temporary text',
    $o$SELECT t.owner, t.table_name, t.num_rows, t.partitioned, t.temporary
         FROM @D@_tables t
        WHERE t.owner IN (@S@)
          AND t.secondary = 'N' AND t.nested = 'NO' AND t.dropped = 'NO'
          AND (t.iot_type IS NULL OR t.iot_type = 'IOT')
          AND (t.owner, t.table_name) NOT IN (SELECT owner, mview_name FROM @D@_mviews)
          AND (t.owner, t.table_name) NOT IN (SELECT log_owner, log_table FROM @D@_mview_logs)$o$);

  CALL pgmover.ora_ft('ora_columns',
    'owner text, table_name text, column_name text, column_id numeric, data_type text, char_length numeric, '
    'data_precision numeric, data_scale numeric, nullable text, virtual_column text, data_default text',
    $o$SELECT c.owner, c.table_name, c.column_name, c.column_id,
              CASE WHEN c.data_type_owner IS NULL THEN c.data_type
                   ELSE c.data_type_owner || '.' || c.data_type END AS data_type,
              c.char_length, c.data_precision, c.data_scale, c.nullable, c.virtual_column, c.data_default
         FROM @D@_tab_cols c
        WHERE c.owner IN (@S@) AND c.hidden_column = 'NO' AND c.column_id IS NOT NULL$o$);

  CALL pgmover.ora_ft('ora_keys',
    'owner text, table_name text, constraint_name text, constraint_type text, status text, validated text, '
    '"deferrable" text, deferred text, column_name text, position numeric',
    $o$SELECT con.owner, con.table_name, con.constraint_name, con.constraint_type, con.status, con.validated,
              con.deferrable, con.deferred, col.column_name, col.position
         FROM @D@_constraints con
         JOIN @D@_cons_columns col
           ON con.owner = col.owner AND con.table_name = col.table_name AND con.constraint_name = col.constraint_name
        WHERE con.owner IN (@S@) AND con.constraint_type IN ('P', 'U')$o$);

  CALL pgmover.ora_ft('ora_fkeys',
    'owner text, table_name text, constraint_name text, status text, validated text, "deferrable" text, deferred text, '
    'delete_rule text, column_name text, position numeric, r_owner text, r_table text, r_column text',
    $o$SELECT con.owner, con.table_name, con.constraint_name, con.status, con.validated, con.deferrable, con.deferred,
              con.delete_rule, col.column_name, col.position,
              r_col.owner AS r_owner, r_col.table_name AS r_table, r_col.column_name AS r_column
         FROM @D@_constraints con
         JOIN @D@_cons_columns col
           ON con.owner = col.owner AND con.table_name = col.table_name AND con.constraint_name = col.constraint_name
         JOIN @D@_cons_columns r_col
           ON con.r_owner = r_col.owner AND con.r_constraint_name = r_col.constraint_name AND col.position = r_col.position
        WHERE con.owner IN (@S@) AND con.constraint_type = 'R'$o$);

  CALL pgmover.ora_ft('ora_checks',
    'owner text, table_name text, constraint_name text, status text, validated text, "deferrable" text, deferred text, '
    'search_condition text',
    $o$SELECT con.owner, con.table_name, con.constraint_name, con.status, con.validated, con.deferrable, con.deferred,
              con.search_condition
         FROM @D@_constraints con
        WHERE con.owner IN (@S@) AND con.constraint_type = 'C'$o$);

  CALL pgmover.ora_ft('ora_indexes',
    'table_owner text, table_name text, index_name text, index_type text, uniqueness text, position numeric, '
    'descend text, column_name text, column_expression text',
    $o$SELECT ic.table_owner, ic.table_name, ic.index_name, i.index_type, i.uniqueness, ic.column_position,
              ic.descend, ic.column_name, ie.column_expression
         FROM @D@_indexes i, @D@_ind_columns ic, @D@_ind_expressions ie
        WHERE i.table_owner IN (@S@)
          AND i.owner            = ic.index_owner
          AND i.index_name       = ic.index_name
          AND i.table_owner      = ic.table_owner
          AND i.table_name       = ic.table_name
          AND ic.index_owner     = ie.index_owner(+)
          AND ic.index_name      = ie.index_name(+)
          AND ic.table_owner     = ie.table_owner(+)
          AND ic.table_name      = ie.table_name(+)
          AND ic.column_position = ie.column_position(+)
          AND i.index_type NOT IN ('LOB', 'DOMAIN', 'IOT - TOP', 'CLUSTER')
          AND NOT EXISTS (SELECT 1 FROM @D@_constraints c
                           WHERE c.owner = i.table_owner AND c.table_name = i.table_name
                             AND COALESCE(c.index_owner, i.owner) = i.owner
                             AND c.index_name = i.index_name)$o$);

  CALL pgmover.ora_ft('ora_sequences',
    'sequence_owner text, sequence_name text, min_value numeric, max_value numeric, increment_by numeric, '
    'cycle_flag text, cache_size numeric, last_number numeric',
    $o$SELECT sequence_owner, sequence_name, min_value, max_value, increment_by, cycle_flag, cache_size, last_number
         FROM @D@_sequences WHERE sequence_owner IN (@S@)$o$);

  CALL pgmover.ora_ft('ora_objects',
    'owner text, object_type text, object_name text',
    $o$SELECT owner, object_type, object_name
         FROM @D@_objects
        WHERE owner IN (@S@) AND generated = 'N'
          AND object_type IN ('PROCEDURE', 'FUNCTION', 'PACKAGE', 'TRIGGER', 'SYNONYM', 'TYPE',
                              'MATERIALIZED VIEW', 'JOB', 'DATABASE LINK')$o$);

  CALL pgmover.ora_ft('ora_tab_comments',
    'owner text, table_name text, comments text',
    $o$SELECT owner, table_name, comments FROM @D@_tab_comments
        WHERE owner IN (@S@) AND table_type = 'TABLE' AND comments IS NOT NULL$o$);

  CALL pgmover.ora_ft('ora_col_comments',
    'owner text, table_name text, column_name text, comments text',
    $o$SELECT owner, table_name, column_name, comments FROM @D@_col_comments
        WHERE owner IN (@S@) AND comments IS NOT NULL$o$);

  CALL pgmover.ora_ft('ora_views',
    'owner text, view_name text, text text',
    $o$SELECT owner, view_name, text FROM @D@_views WHERE owner IN (@S@)$o$,
    greatest(pgmover.cfg('ora_max_long', '32767')::int, 1048576));

  CALL pgmover.ora_ft('ora_part_tables',
    'owner text, table_name text, partitioning_type text, subpartitioning_type text, interval text',
    $o$SELECT p.owner, p.table_name, p.partitioning_type, p.subpartitioning_type, p.interval
         FROM @D@_part_tables p WHERE owner IN (@S@)$o$);

  CALL pgmover.ora_ft('ora_part_keys',
    'owner text, name text, lvl text, column_name text, column_position numeric',
    $o$SELECT owner, name, 'P' AS lvl, column_name, column_position FROM @D@_part_key_columns
        WHERE owner IN (@S@) AND TRIM(object_type) = 'TABLE'
       UNION ALL
       SELECT owner, name, 'S' AS lvl, column_name, column_position FROM @D@_subpart_key_columns
        WHERE owner IN (@S@) AND TRIM(object_type) = 'TABLE'$o$);

  CALL pgmover.ora_ft('ora_partitions',
    'table_owner text, table_name text, partition_name text, partition_position numeric, high_value text',
    $o$SELECT table_owner, table_name, partition_name, partition_position, high_value
         FROM @D@_tab_partitions WHERE table_owner IN (@S@)$o$);

  CALL pgmover.ora_ft('ora_subpartitions',
    'table_owner text, table_name text, partition_name text, subpartition_name text, subpartition_position numeric, high_value text',
    $o$SELECT table_owner, table_name, partition_name, subpartition_name, subpartition_position, high_value
         FROM @D@_tab_subpartitions WHERE table_owner IN (@S@)$o$);

  -- 로컬 사본 (이후 조인은 전부 로컬에서)
  FOR r IN SELECT unnest(ARRAY['tables', 'columns', 'keys', 'fkeys', 'checks', 'indexes', 'sequences', 'objects',
                               'tab_comments', 'col_comments', 'views', 'part_tables', 'part_keys',
                               'partitions', 'subpartitions']) AS n LOOP
    EXECUTE format('DROP TABLE IF EXISTS pgmover.%I', 'oc_' || r.n);
    EXECUTE format('CREATE TABLE pgmover.%I AS SELECT * FROM pgmover.%I', 'oc_' || r.n, 'ora_' || r.n);
  END LOOP;

  -- identity 컬럼 (12c+. 11g 에는 뷰가 없으니 실패해도 계속)
  DROP TABLE IF EXISTS pgmover.oc_identity;
  BEGIN
    CALL pgmover.ora_ft('ora_identity',
      'owner text, table_name text, column_name text, generation_type text, sequence_name text',
      $o$SELECT owner, table_name, column_name, generation_type, sequence_name
           FROM @D@_tab_identity_cols WHERE owner IN (@S@)$o$);
    CREATE TABLE pgmover.oc_identity AS SELECT * FROM pgmover.ora_identity;
  EXCEPTION WHEN OTHERS THEN
    CREATE TABLE pgmover.oc_identity (owner text, table_name text, column_name text, generation_type text, sequence_name text);
    INSERT INTO pgmover.issues (level, object, msg) VALUES ('INFO', NULL, 'identity 컬럼 정보 조회 불가 (11g 이하?): ' || SQLERRM);
  END;

  -- PL/SQL 원본 (참고용이라 실패해도 계속)
  DROP TABLE IF EXISTS pgmover.oc_source;
  BEGIN
    CALL pgmover.ora_ft('ora_source',
      'owner text, obj_type text, obj_name text, line_no numeric, line_text text',
      $o$SELECT owner, type AS obj_type, name AS obj_name, line AS line_no, text AS line_text
           FROM @D@_source
          WHERE owner IN (@S@)
            AND type IN ('PROCEDURE', 'FUNCTION', 'PACKAGE', 'PACKAGE BODY', 'TRIGGER', 'TYPE', 'TYPE BODY')
            AND name NOT LIKE 'SYS$_PLSQL$_%' ESCAPE '$' AND name NOT LIKE 'SYSTP%' AND name NOT LIKE 'BIN$%'$o$);
    CREATE TABLE pgmover.oc_source AS SELECT * FROM pgmover.ora_source;
  EXCEPTION WHEN OTHERS THEN
    CREATE TABLE pgmover.oc_source (owner text, obj_type text, obj_name text, line_no numeric, line_text text);
    INSERT INTO pgmover.issues (level, object, msg) VALUES ('INFO', NULL, 'PL/SQL 원본 조회 불가: ' || SQLERRM);
  END;
END $body$;

-- PL/SQL 원본에서 손봐야 하는 기능 찾기. 주석과 문자열은 빼고 봄 (문자열로 만든 동적 SQL 안은 못 봄)
--   점수: 1 단순 치환 / 2~3 구조를 바꿔야 함 / 5 PostgreSQL 에 바로 대응되는 게 없음
CREATE FUNCTION pgmover.ora_plsql_scan(p_type text, p_src text, OUT level text, OUT score int, OUT features text[], OUT guides text[])
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  s     text;
  n     int := cardinality(string_to_array(rtrim(p_src, E'\n'), E'\n'));
  hard  boolean;
BEGIN
  IF p_src ~* '^\s*\S+(\s+body)?\s+\S+\s+wrapped\M' THEN
    level := '어려움'; score := 99; features := '{암호화(WRAPPED)}'; guides := '{원본을 볼 수 없음. 개발사나 형상관리에서 소스를 받아야 함}';
    RETURN;
  END IF;
  s := regexp_replace(p_src, 'q''\[[^]]*\]''|q''\{[^}]*\}''|q''\([^)]*\)''|--[^\n]*|/\*([^*]|\*+[^*/])*\*+/|''([^'']|'''')*''', ' ', 'gi');
  SELECT coalesce(sum(p), 0), coalesce(array_agg(f ORDER BY o), '{}'), coalesce(array_agg(g ORDER BY o), '{}'), coalesce(bool_or(p >= 5), false)
    INTO score, features, guides, hard
    FROM (VALUES
      (1, 5, '자율 트랜잭션', '\mAUTONOMOUS_TRANSACTION\M', 'dblink 로 별도 세션에서 실행하거나 설계 변경'),
      (2, 5, 'DB 링크', '[\w$#"]@[\w$#"]', 'postgres_fdw / oracle_fdw foreign table'),
      (3, 5, '파일/네트워크 패키지', '\mUTL_(FILE|HTTP|SMTP|TCP|MAIL)\M', 'DB 밖(배치, 애플리케이션)으로 빼거나 확장 사용'),
      (4, 5, '작업 예약', '\mDBMS_(JOB|SCHEDULER)\M', 'pg_cron 또는 OS cron'),
      (5, 5, 'DBMS_SQL', '\mDBMS_SQL\M', 'EXECUTE ... USING 으로 다시 작성'),
      (6, 3, '기타 내장 패키지', '\mDBMS_(?!OUTPUT\M|SQL\M|JOB\M|SCHEDULER\M|RANDOM\M|LOB\M|LOCK\M)\w+', '대응 기능을 하나씩 확인 (orafce 에 일부 있음)'),
      (7, 2, 'DBMS_LOB', '\mDBMS_LOB\M', 'text/bytea 함수 (length, substr, ||)'),
      (8, 2, 'DBMS_LOCK', '\mDBMS_LOCK\M', 'pg_advisory_lock / pg_sleep'),
      (9, 1, 'DBMS_RANDOM', '\mDBMS_RANDOM\M', 'random()'),
      (10, 1, 'DBMS_OUTPUT', '\mDBMS_OUTPUT\M', 'RAISE NOTICE'),
      (11, 3, '트랜잭션 제어(COMMIT/ROLLBACK)', '\m(COMMIT|ROLLBACK|SAVEPOINT)\M', 'PROCEDURE 에서만 가능. 함수나 EXCEPTION 이 있는 블록 안에서는 불가'),
      (12, 3, 'BULK COLLECT / FORALL', '\m(BULK\s+COLLECT|FORALL)\M', '한 문장 SQL 로 합치거나 array_agg + unnest'),
      (13, 3, '컬렉션 타입', '\m(INDEX\s+BY|TABLE\s+OF|VARRAY)\M', '배열, 복합 타입, 임시 테이블'),
      (14, 2, '동적 SQL', '\mEXECUTE\s+IMMEDIATE\M', 'EXECUTE ... INTO ... USING (바인드 :1 -> $1)'),
      (15, 2, 'REF CURSOR', '\m(SYS_REFCURSOR|REF\s+CURSOR)\M', 'refcursor 또는 RETURNS TABLE'),
      (16, 2, '커서 속성', '%\s*(FOUND|NOTFOUND|ROWCOUNT|ISOPEN)\M', 'FOUND / GET DIAGNOSTICS ... ROW_COUNT'),
      (17, 2, 'PIPELINED 함수', '\m(PIPELINED|PIPE\s+ROW)\M', 'RETURNS SETOF + RETURN NEXT'),
      (18, 3, 'CONNECT BY', '\mCONNECT\s+BY\M', 'WITH RECURSIVE (뷰로 만들어 돌리면 pgmover 변환문을 참고할 수 있음)'),
      (19, 2, '(+) 조인', '\(\s*\+\s*\)', 'LEFT JOIN'),
      (20, 1, 'ROWNUM', '\mROWNUM\M', 'LIMIT 또는 row_number()'),
      (21, 2, 'MERGE', '\mMERGE\s+INTO\M', 'PG15+ MERGE 또는 INSERT ... ON CONFLICT'),
      (22, 1, '시퀀스', '\.\s*(NEXTVAL|CURRVAL)\M', 'nextval(''시퀀스'')'),
      (23, 1, '오라클 내장 함수', '\m(NVL|NVL2|DECODE|SYSDATE|SYSTIMESTAMP|ADD_MONTHS|MONTHS_BETWEEN|LAST_DAY|INSTR|TO_DATE|SYS_GUID)\M', 'coalesce, CASE, localtimestamp 등'),
      (24, 1, 'RAISE_APPLICATION_ERROR', '\mRAISE_APPLICATION_ERROR\M', 'RAISE EXCEPTION ... USING ERRCODE'),
      (25, 1, 'SQLCODE', '\mSQLCODE\M', 'SQLSTATE (번호 체계가 다름)'),
      (26, 1, 'OUT 파라미터', '\m(IN\s+)?OUT\s+(NOCOPY\s+)?\w', '문법은 있으나 호출하는 쪽 확인'),
      (27, 5, 'GOTO', '\mGOTO\M', 'LOOP / EXIT / CONTINUE 로 다시 작성'),
      (28, 2, '중첩 프로시저/함수', '^\s*(PROCEDURE|FUNCTION)\M.*\m(IS|AS)\M.*\m(PROCEDURE|FUNCTION)\M\s+\w+', '바깥으로 꺼내 별도 함수로')
      ) v(o, p, f, re, g)
   WHERE s ~* v.re AND NOT (v.o = 28 AND p_type NOT IN ('PROCEDURE', 'FUNCTION'));

  IF p_type LIKE 'PACKAGE%' THEN
    score := score + 2; features := features || '패키지'::text; guides := guides || '스키마 + 개별 함수 (패키지명.함수명 -> 스키마.함수명)'::text;
    -- 첫 함수/프로시저 앞의 변수 선언 = 세션 동안 유지되는 전역 변수
    IF regexp_replace(s, '\m(FUNCTION|PROCEDURE)\M.*$', '', 'i') ~*
         '[;\s]\w+\s+(NUMBER|VARCHAR2|DATE|TIMESTAMP|PLS_INTEGER|BINARY_INTEGER|INTEGER|BOOLEAN|CLOB|[\w.]+%(ROW)?TYPE)\M[^;]*;' THEN
      score := score + 3; features := features || '패키지 전역 변수'::text; guides := guides || 'set_config/current_setting 또는 임시 테이블'::text;
    END IF;
  ELSIF p_type = 'TRIGGER' THEN
    score := score + 1; features := features || '트리거'::text; guides := guides || '트리거 함수 + CREATE TRIGGER 로 분리, :NEW/:OLD -> NEW/OLD, 끝에 RETURN NEW'::text;
    IF s ~* '\mCOMPOUND\s+TRIGGER\M' THEN
      score := score + 4; features := features || 'COMPOUND TRIGGER'::text; guides := guides || '시점별 트리거로 나누고 상태는 전이 테이블(REFERENCING)로'::text;
    END IF;
    IF s ~* '\mON\s+(DATABASE|\w*\.?SCHEMA)\M' THEN
      score := score + 5; hard := true; features := features || 'DDL/시스템 트리거'::text; guides := guides || 'EVENT TRIGGER (LOGON 은 PG17+)'::text;
    END IF;
  ELSIF p_type LIKE 'TYPE%' THEN
    score := score + 1; features := features || '사용자 정의 타입'::text; guides := guides || 'CREATE TYPE (메서드는 별도 함수로)'::text;
    IF p_type = 'TYPE BODY' THEN score := score + 4; END IF;
  END IF;
  score := score + n / 100;
  level := CASE WHEN hard OR score >= 10 THEN '어려움' WHEN score >= 4 THEN '보통' ELSE '쉬움' END;
END $$;

-- 정규화: oc_* -> pgmover.tables/columns/...
CREATE PROCEDURE pgmover.ora_normalize() LANGUAGE plpgsql AS $body$
DECLARE
  pt      record;
  p       record;
  sp      record;
  v_keys  text[];
  v_sub   text[];
  v_prev  text;
  v_sprev text;
  v_bound text;
  v_cnt   int;
  v_fail  text;
  v_pname text;
  v_part_on boolean := pgmover.cfg('ora_partitions', 'on') = 'on';
BEGIN
  IF NOT EXISTS (SELECT FROM pgmover.oc_tables) THEN
    PERFORM pgmover.fail(3023, '소스에서 테이블을 하나도 못 읽음 (SRC_SCHEMAS 대문자 확인, 접속 유저의 SELECT 권한 확인)', 'no table found in the source (check that SRC_SCHEMAS is uppercase and the user has SELECT privilege)');
  END IF;

  DROP TABLE IF EXISTS pgmover.oc_coltypes;
  CREATE TABLE pgmover.oc_coltypes AS SELECT pgmover.ora_coltypes() AS types;

  -- tables (GTT 는 제외)
  INSERT INTO pgmover.tables (src_schema, src_table, tgt_schema, tgt_table, est_rows)
  SELECT owner, table_name, pgmover.tgt_schema(owner), pgmover.tgt_name(table_name), num_rows::bigint
    FROM pgmover.oc_tables WHERE temporary = 'N' ORDER BY owner, table_name;

  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'MANUAL', owner || '.' || table_name,
         'GTT(Global Temporary Table): 이관 안 함. 가이드: PostgreSQL 임시테이블은 세션마다 CREATE 해야 함 '
         || '-> 애플리케이션에서 CREATE TEMP TABLE 하거나 일반 테이블+세션키 컬럼으로 설계 변경'
    FROM pgmover.oc_tables WHERE temporary = 'Y';

  -- columns
  INSERT INTO pgmover.columns (table_id, pos, src_col, tgt_col, src_type, tgt_type, not_null, src_default, tgt_default)
  SELECT t.id, c.column_id::int, c.column_name, pgmover.tgt_name(c.column_name),
         c.data_type || CASE WHEN c.data_type IN ('VARCHAR2', 'NVARCHAR2', 'CHAR', 'NCHAR') THEN '(' || c.char_length || ')'
                             WHEN c.data_type = 'NUMBER' AND c.data_precision IS NOT NULL
                                  THEN '(' || c.data_precision || ',' || coalesce(c.data_scale, 0) || ')'
                             ELSE '' END,
         pgmover.ora_type(c.data_type, c.char_length::int, c.data_precision::int, c.data_scale::int),
         c.nullable = 'N',
         nullif(btrim(c.data_default), ''),
         CASE WHEN c.virtual_column = 'NO' THEN pgmover.ora_default(c.data_default, c.owner) END
    FROM pgmover.oc_columns c
    JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name;

  -- identity
  UPDATE pgmover.columns c
     SET identity = CASE WHEN i.generation_type = 'ALWAYS' THEN 'ALWAYS' ELSE 'BY DEFAULT' END,
         identity_start = s.last_number,
         tgt_default = NULL
    FROM pgmover.oc_identity i
    JOIN pgmover.tables t ON t.src_schema = i.owner AND t.src_table = i.table_name
    LEFT JOIN pgmover.oc_sequences s ON s.sequence_owner = i.owner AND s.sequence_name = i.sequence_name
   WHERE c.table_id = t.id AND c.src_col = i.column_name;

  -- PostgreSQL identity 는 정수 타입만 가능 (오라클 identity 는 보통 정밀도 없는 NUMBER)
  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'INFO', t.src_schema || '.' || t.src_table || '.' || c.src_col,
         'identity 컬럼 ' || c.src_type || ' -> bigint (PostgreSQL identity 는 정수 타입만 가능)'
    FROM pgmover.columns c JOIN pgmover.tables t ON t.id = c.table_id
   WHERE c.identity IS NOT NULL AND c.tgt_type !~ '^(smallint|integer|bigint)$';
  UPDATE pgmover.columns SET tgt_type = 'bigint'
   WHERE identity IS NOT NULL AND tgt_type !~ '^(smallint|integer|bigint)$';

  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'MANUAL', c.owner || '.' || c.table_name || '.' || c.column_name,
         '가상 컬럼 -> 값만 일반 컬럼으로 이관됨. 가이드: 생성 컬럼으로 바꾸려면 '
         || 'ALTER TABLE ' || pgmover.rel(t.id) || ' DROP COLUMN ' || quote_ident(pgmover.tgt_name(c.column_name))
         || '; ALTER TABLE ' || pgmover.rel(t.id) || ' ADD COLUMN ' || quote_ident(pgmover.tgt_name(c.column_name))
         || ' <타입> GENERATED ALWAYS AS (' || coalesce(pgmover.ora_expr(btrim(c.data_default)), '?') || ') STORED;'
    FROM pgmover.oc_columns c JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name
   -- XMLTYPE 은 실제 데이터가 있는 컬럼인데도 딕셔너리에 VIRTUAL_COLUMN = YES 로 나옴 (저장은 숨은 컬럼) -> 제외
   WHERE c.virtual_column = 'YES' AND c.data_type !~ '(^|\.)XMLTYPE$';

  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'WARN', c.owner || '.' || c.table_name || '.' || c.column_name,
         c.data_type || ': PostgreSQL 은 마이크로초(6자리)까지 -> 초 이하 7자리부터 반올림됨 (full 검증도 같은 값으로 봄). '
         || '23:59:59.9999995 이상은 다음 날이 됨 (9999-12-31 23:59:59.999999999 -> 10000-01-01)'
    FROM pgmover.oc_columns c JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name
   WHERE c.data_type ~ '^TIMESTAMP\([7-9]\)';

  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'INFO', c.owner || '.' || c.table_name || '.' || c.column_name,
         CASE WHEN c.data_type = 'FLOAT' THEN 'FLOAT -> numeric (손실 방지). 필요하면 이관 후 double precision 으로 변경'
              WHEN c.data_type ~ 'TIME ZONE' THEN c.data_type || ' -> timestamptz (시각은 동일, 원래 타임존 표기는 보존 안 됨)'
              WHEN c.data_type = 'BFILE' THEN 'BFILE -> bytea (파일 내용을 읽어서 저장)'
              ELSE c.data_type || ': ORA_MAX_LONG 보다 긴 값이 있으면 ORA-01406 으로 청크 실패 -> 값 올려서 data 재실행' END
    FROM pgmover.oc_columns c JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name
   WHERE c.data_type IN ('FLOAT', 'BFILE', 'LONG', 'LONG RAW')
      OR c.data_type ~ 'TIME ZONE' OR c.data_type ~ '(^|\.)XMLTYPE$';

  -- 비활성(DISABLED) 제약: 만들지 않음
  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'MANUAL', x.owner || '.' || x.table_name || '.' || x.constraint_name,
         '비활성(DISABLED) ' || x.kind || ' 제약 -> 생성 안 함. 필요하면 데이터 확인 후 수동 생성'
    FROM (SELECT DISTINCT owner, table_name, constraint_name, CASE constraint_type WHEN 'P' THEN 'PK' ELSE 'UNIQUE' END kind
            FROM pgmover.oc_keys WHERE status <> 'ENABLED'
          UNION ALL SELECT DISTINCT owner, table_name, constraint_name, 'FK' FROM pgmover.oc_fkeys WHERE status <> 'ENABLED'
          UNION ALL SELECT owner, table_name, constraint_name, 'CHECK' FROM pgmover.oc_checks
                     WHERE status <> 'ENABLED' AND btrim(search_condition) !~ '^"[^"]+" IS NOT NULL$') x
    JOIN pgmover.tables t ON t.src_schema = x.owner AND t.src_table = x.table_name;

  -- PK / UK
  INSERT INTO pgmover.constraints (table_id, name, ctype, cols, validated, can_defer, init_defer)
  SELECT t.id, pgmover.tgt_name(k.constraint_name), lower(k.constraint_type),
         array_agg(pgmover.tgt_name(k.column_name) ORDER BY k.position),
         bool_and(k.validated = 'VALIDATED'), bool_and(k.deferrable = 'DEFERRABLE'), bool_and(k.deferred = 'DEFERRED')
    FROM pgmover.oc_keys k JOIN pgmover.tables t ON t.src_schema = k.owner AND t.src_table = k.table_name
   WHERE k.status = 'ENABLED'
   GROUP BY t.id, k.constraint_name, k.constraint_type;

  -- FK
  INSERT INTO pgmover.constraints (table_id, name, ctype, cols, ref_schema, ref_table, ref_cols, on_delete,
                                 validated, can_defer, init_defer)
  SELECT t.id, pgmover.tgt_name(f.constraint_name), 'f',
         array_agg(pgmover.tgt_name(f.column_name) ORDER BY f.position),
         f.r_owner, f.r_table,
         array_agg(pgmover.tgt_name(f.r_column) ORDER BY f.position),
         max(f.delete_rule),
         bool_and(f.validated = 'VALIDATED'), bool_and(f.deferrable = 'DEFERRABLE'), bool_and(f.deferred = 'DEFERRED')
    FROM pgmover.oc_fkeys f JOIN pgmover.tables t ON t.src_schema = f.owner AND t.src_table = f.table_name
   WHERE f.status = 'ENABLED'
   GROUP BY t.id, f.constraint_name, f.r_owner, f.r_table;

  -- CHECK ("COL" IS NOT NULL 형태는 NOT NULL 로 이미 반영되므로 제외)
  INSERT INTO pgmover.constraints (table_id, name, ctype, expr, validated, can_defer, init_defer)
  SELECT t.id, pgmover.tgt_name(c.constraint_name), 'c', pgmover.ora_sql(pgmover.ora_expr(c.search_condition), 'expr'),
         c.validated = 'VALIDATED', c.deferrable = 'DEFERRABLE', c.deferred = 'DEFERRED'
    FROM pgmover.oc_checks c JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name
   WHERE c.status = 'ENABLED' AND c.search_condition IS NOT NULL
     AND btrim(c.search_condition) !~ '^"[^"]+" IS NOT NULL$';

  -- 인덱스: DESC 컬럼은 오라클에서 "COL" 식으로 저장됨 -> 컬럼으로. 그 외 식은 변환해서 시도
  INSERT INTO pgmover.indexes (table_id, name, is_unique, cols, exprs, descs)
  SELECT t.id, pgmover.tgt_name(i.index_name), bool_or(i.uniqueness = 'UNIQUE'),
         array_agg(CASE WHEN i.column_expression IS NULL THEN pgmover.tgt_name(i.column_name)
                        WHEN btrim(i.column_expression) ~ '^"[^"]+"$'
                             THEN pgmover.tgt_name(substring(btrim(i.column_expression) FROM '^"([^"]+)"$')) END
                   ORDER BY i.position),
         array_agg(CASE WHEN i.column_expression IS NOT NULL AND btrim(i.column_expression) !~ '^"[^"]+"$'
                        THEN pgmover.ora_sql(pgmover.ora_expr(btrim(i.column_expression)), 'index', pgmover.tgt_schema(i.table_owner)) END ORDER BY i.position),
         array_agg(i.descend = 'DESC' ORDER BY i.position)
    FROM pgmover.oc_indexes i JOIN pgmover.tables t ON t.src_schema = i.table_owner AND t.src_table = i.table_name
   GROUP BY t.id, i.index_name;

  INSERT INTO pgmover.issues (level, object, msg)
  SELECT DISTINCT 'INFO', i.table_owner || '.' || i.table_name || '.' || i.index_name,
         i.index_type || ' 인덱스 -> btree 로 생성'
    FROM pgmover.oc_indexes i JOIN pgmover.tables t ON t.src_schema = i.table_owner AND t.src_table = i.table_name
   WHERE i.index_type NOT IN ('NORMAL', 'FUNCTION-BASED NORMAL');

  -- TO_CHAR(날짜, 형식) 인덱스: PostgreSQL to_char 는 STABLE 이라 인덱스에 못 씀 -> timestamp 전용 IMMUTABLE 함수
  INSERT INTO pgmover.helpers (tgt_schema, name, sql)
  SELECT DISTINCT t.tgt_schema, 'ora_to_char',
         format('CREATE FUNCTION %I.ora_to_char(timestamp, text) RETURNS text LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT to_char($1, $2) $f$', t.tgt_schema)
    FROM pgmover.indexes i JOIN pgmover.tables t ON t.id = i.table_id
   WHERE t.migrate AND array_to_string(i.exprs, ' ') ~ '\mora_to_char\(';
  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'INFO', t.src_schema || '.' || t.src_table || '.' || i.name,
         format('TO_CHAR 인덱스 -> %I.ora_to_char() 로 생성. 조회 조건도 같은 함수로 써야 이 인덱스를 탐 ', t.tgt_schema)
         || '(날짜 범위 조건으로 바꾸고 일반 인덱스를 쓰는 편이 나음)'
    FROM pgmover.indexes i JOIN pgmover.tables t ON t.id = i.table_id
   WHERE t.migrate AND array_to_string(i.exprs, ' ') ~ '\mora_to_char\(';

  -- 시퀀스 (last_number = 캐시분까지 반영된 다음 값이라 그대로 START 로 써도 중복 없음)
  INSERT INTO pgmover.sequences (src_schema, name, tgt_schema, inc, minv, maxv, startv, cache, cycle)
  SELECT sequence_owner, pgmover.tgt_name(sequence_name), pgmover.tgt_schema(sequence_owner),
         increment_by, min_value, max_value, last_number, cache_size, cycle_flag = 'Y'
    FROM pgmover.oc_sequences
   WHERE sequence_name NOT LIKE 'ISEQ$$%';

  -- 코멘트
  INSERT INTO pgmover.comments (table_id, col, txt)
  SELECT t.id, NULL, c.comments
    FROM pgmover.oc_tab_comments c JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name;
  INSERT INTO pgmover.comments (table_id, col, txt)
  SELECT t.id, pgmover.tgt_name(c.column_name), c.comments
    FROM pgmover.oc_col_comments c JOIN pgmover.tables t ON t.src_schema = c.owner AND t.src_table = c.table_name;

  -- 뷰 (컬럼 목록을 명시해서 오라클 별칭/대소문자 차이를 없앰)
  INSERT INTO pgmover.views (src_schema, src_view, tgt_schema, tgt_view, cols, src_text, sql)
  SELECT v.owner, v.view_name, pgmover.tgt_schema(v.owner), pgmover.tgt_name(v.view_name), vc.cols, v.text,
         format('CREATE VIEW %I.%I (%s) AS %s', pgmover.tgt_schema(v.owner), pgmover.tgt_name(v.view_name),
                pgmover.qcols(vc.cols), pgmover.ora_view_text(v.text))
    FROM pgmover.oc_views v
    LEFT JOIN LATERAL (SELECT array_agg(pgmover.tgt_name(c.column_name) ORDER BY c.column_id) cols
                         FROM pgmover.oc_columns c WHERE c.owner = v.owner AND c.table_name = v.view_name) vc ON true
   ORDER BY v.owner, v.view_name;

  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'INFO', v.owner || '.' || v.view_name, 'WITH READ ONLY 뷰 -> 일반 뷰로 생성 (읽기전용 강제는 권한으로)'
    FROM pgmover.oc_views v WHERE v.text ~* 'with\s+read\s+only';
  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'WARN', src_schema || '.' || src_view,
         '|| 문자열 연결이 변환되지 않고 남음: 오라클은 ''a'' || NULL = ''a'', PostgreSQL 은 NULL -> concat() 또는 coalesce(col, '''') 로 감싸기'
    FROM pgmover.views WHERE '||' = ANY (pgmover.ora_tok(sql));
  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'INFO', src_schema || '.' || src_view, 'ROWNUM -> LIMIT / row_number(). 정렬이 없으면 어떤 행이 나올지는 오라클에서도 정해져 있지 않음'
    FROM pgmover.views WHERE 'ROWNUM' = ANY (SELECT upper(x) FROM unnest(pgmover.ora_tok(src_text)) x) AND sql ~ '\m(LIMIT|row_number)\M';

  -- 이 툴이 변환하지 않는 객체 (PL/SQL, 트리거 등)
  INSERT INTO pgmover.issues (level, object, msg)
  SELECT 'MANUAL', owner || ' ' || object_type,
         count(*) || '개 이관 안 함 (수동 변환 대상): '
         || array_to_string((array_agg(object_name ORDER BY object_name))[1:30], ', ')
         || CASE WHEN count(*) > 30 THEN ' ... (전체 목록은 manual/plsql_objects.txt)' ELSE '' END
    FROM pgmover.oc_objects GROUP BY owner, object_type ORDER BY owner, object_type;

  -- PL/SQL 원본 + 난이도
  IF to_regclass('pgmover.oc_source') IS NOT NULL THEN
    INSERT INTO pgmover.plsql (src_schema, obj_type, name, lines, src, level, score, features, guides)
    SELECT o.owner, o.obj_type, o.obj_name, o.n, 'CREATE OR REPLACE ' || o.src, x.level, x.score, x.features, x.guides
      FROM (SELECT owner, obj_type, obj_name, count(*) AS n,
                   rtrim(string_agg(CASE WHEN line_text LIKE E'%\n' THEN line_text ELSE line_text || E'\n' END, '' ORDER BY line_no), E'\n ') AS src
              FROM pgmover.oc_source GROUP BY owner, obj_type, obj_name) o,
           LATERAL pgmover.ora_plsql_scan(o.obj_type, o.src) x
     ORDER BY 1, 2, 3;
    -- 목록에는 있는데 원본이 안 보이는 것 (ORA_DICT=all 이면 권한 있는 것만 보임)
    INSERT INTO pgmover.plsql (src_schema, obj_type, name, level)
    SELECT o.owner, o.object_type, o.object_name, '원본없음'
      FROM pgmover.oc_objects o
     WHERE o.object_type IN ('PROCEDURE', 'FUNCTION', 'PACKAGE', 'TRIGGER', 'TYPE')
       AND NOT EXISTS (SELECT FROM pgmover.plsql q WHERE (q.src_schema, q.obj_type, q.name) = (o.owner, o.object_type, o.object_name));
    INSERT INTO pgmover.issues (level, object, msg)
    SELECT 'MANUAL', src_schema || ' PL/SQL',
           format('원본 %s개 추출 (쉬움 %s / 보통 %s / 어려움 %s / 원본 못 읽음 %s). report 의 수동 작업 폴더 plsql/ 와 plsql_summary.txt',
                  count(src), count(*) FILTER (WHERE level = '쉬움'), count(*) FILTER (WHERE level = '보통'),
                  count(*) FILTER (WHERE level = '어려움'), count(*) FILTER (WHERE level = '원본없음'))
      FROM pgmover.plsql GROUP BY src_schema;
  END IF;

  -- 파티션
  FOR pt IN
    SELECT x.*, t.id AS table_id
      FROM pgmover.oc_part_tables x JOIN pgmover.tables t ON t.src_schema = x.owner AND t.src_table = x.table_name
     ORDER BY t.id
  LOOP
    IF NOT v_part_on THEN
      INSERT INTO pgmover.issues (level, object, msg)
      VALUES ('MANUAL', pt.owner || '.' || pt.table_name, '파티션 테이블 -> ORA_PARTITIONS=off 라서 일반 테이블로 생성');
      CONTINUE;
    END IF;

    v_fail := NULL;
    SELECT array_agg(pgmover.tgt_name(column_name) ORDER BY column_position) INTO v_keys
      FROM pgmover.oc_part_keys WHERE owner = pt.owner AND name = pt.table_name AND lvl = 'P';
    SELECT array_agg(pgmover.tgt_name(column_name) ORDER BY column_position) INTO v_sub
      FROM pgmover.oc_part_keys WHERE owner = pt.owner AND name = pt.table_name AND lvl = 'S';

    IF pt.partitioning_type NOT IN ('RANGE', 'LIST', 'HASH') THEN
      v_fail := pt.partitioning_type || ' 파티셔닝은 PostgreSQL 에 대응 없음';
    ELSIF coalesce(pt.subpartitioning_type, 'NONE') NOT IN ('NONE', 'RANGE', 'LIST', 'HASH') THEN
      v_fail := pt.subpartitioning_type || ' 서브파티셔닝은 PostgreSQL 에 대응 없음';
    ELSIF v_keys IS NULL THEN
      v_fail := '파티션 키 정보를 못 읽음';
    ELSIF pt.partitioning_type = 'LIST' AND cardinality(v_keys) > 1 THEN
      v_fail := '다중 컬럼 LIST 파티션은 PostgreSQL 미지원';
    ELSIF coalesce(pt.subpartitioning_type, 'NONE') = 'LIST' AND cardinality(v_sub) > 1 THEN
      v_fail := '다중 컬럼 LIST 서브파티션은 PostgreSQL 미지원';
    END IF;

    -- 파티션 경계 변환 (하나라도 실패하면 이 테이블은 일반 테이블로)
    IF v_fail IS NULL THEN
      SELECT count(*) INTO v_cnt FROM pgmover.oc_partitions WHERE table_owner = pt.owner AND table_name = pt.table_name;
      v_prev := NULL;
      <<parts>>
      FOR p IN SELECT * FROM pgmover.oc_partitions WHERE table_owner = pt.owner AND table_name = pt.table_name
                ORDER BY partition_position LOOP
        IF pt.partitioning_type = 'HASH' THEN
          v_bound := format('FOR VALUES WITH (MODULUS %s, REMAINDER %s)', v_cnt, p.partition_position::int - 1);
        ELSE
          v_bound := pgmover.ora_bound(pt.partitioning_type, p.high_value, v_prev, cardinality(v_keys));
        END IF;
        IF v_bound IS NULL THEN
          v_fail := '파티션 ' || p.partition_name || ' 경계값 변환 불가: ' || coalesce(p.high_value, '(null)');
          EXIT parts;
        END IF;
        v_pname := pgmover.trunc63(pgmover.tgt_name(pt.table_name) || '_' || pgmover.tgt_name(p.partition_name));
        INSERT INTO pgmover.partitions (table_id, lvl, pos, sub_pos, src_name, name, bound)
        VALUES (pt.table_id, 1, p.partition_position, 0, p.partition_name, v_pname, v_bound);
        v_prev := p.high_value;

        IF coalesce(pt.subpartitioning_type, 'NONE') <> 'NONE' THEN
          SELECT count(*) INTO v_cnt FROM pgmover.oc_subpartitions
           WHERE table_owner = pt.owner AND table_name = pt.table_name AND partition_name = p.partition_name;
          v_sprev := NULL;
          FOR sp IN SELECT * FROM pgmover.oc_subpartitions
                     WHERE table_owner = pt.owner AND table_name = pt.table_name AND partition_name = p.partition_name
                     ORDER BY subpartition_position LOOP
            IF pt.subpartitioning_type = 'HASH' THEN
              v_bound := format('FOR VALUES WITH (MODULUS %s, REMAINDER %s)', v_cnt, sp.subpartition_position::int - 1);
            ELSE
              v_bound := pgmover.ora_bound(pt.subpartitioning_type, sp.high_value, v_sprev, cardinality(v_sub));
            END IF;
            IF v_bound IS NULL THEN
              v_fail := '서브파티션 ' || sp.subpartition_name || ' 경계값 변환 불가: ' || coalesce(sp.high_value, '(null)');
              EXIT parts;
            END IF;
            INSERT INTO pgmover.partitions (table_id, lvl, pos, sub_pos, src_name, name, parent, bound)
            VALUES (pt.table_id, 2, p.partition_position, sp.subpartition_position, sp.subpartition_name,
                    pgmover.trunc63(pgmover.tgt_name(pt.table_name) || '_' || pgmover.tgt_name(sp.subpartition_name)),
                    v_pname, v_bound);
            v_sprev := sp.high_value;
          END LOOP;
          SELECT count(*) INTO v_cnt FROM pgmover.oc_partitions WHERE table_owner = pt.owner AND table_name = pt.table_name;
        END IF;
      END LOOP;
    END IF;

    IF v_fail IS NOT NULL THEN
      DELETE FROM pgmover.partitions WHERE table_id = pt.table_id;
      INSERT INTO pgmover.issues (level, object, msg)
      VALUES ('MANUAL', pt.owner || '.' || pt.table_name,
              '파티션 테이블 -> 일반 테이블로 생성됨 (' || v_fail || '). 가이드: 데이터 이관/검증 후 '
              || '새 파티션 테이블을 만들고 INSERT INTO 새테이블 SELECT * FROM 기존테이블 로 옮긴 뒤 이름 교체');
    ELSE
      UPDATE pgmover.tables
         SET part_type = pt.partitioning_type, part_cols = v_keys,
             sub_type = CASE WHEN coalesce(pt.subpartitioning_type, 'NONE') <> 'NONE' THEN pt.subpartitioning_type END,
             sub_cols = CASE WHEN coalesce(pt.subpartitioning_type, 'NONE') <> 'NONE' THEN v_sub END
       WHERE id = pt.table_id;
      INSERT INTO pgmover.issues (level, object, msg)
      SELECT 'INFO', pt.owner || '.' || pt.table_name,
             pt.partitioning_type || coalesce('-' || nullif(pt.subpartitioning_type, 'NONE'), '') || ' 파티션 테이블 -> '
             || 'PostgreSQL 선언적 파티션으로 생성 (파티션 ' || count(*) FILTER (WHERE lvl = 1) || '개'
             || coalesce(', 서브파티션 ' || nullif(count(*) FILTER (WHERE lvl = 2), 0) || '개', '') || ')'
        FROM pgmover.partitions WHERE table_id = pt.table_id;
      IF pt.interval IS NOT NULL THEN
        INSERT INTO pgmover.issues (level, object, msg)
        VALUES ('MANUAL', pt.owner || '.' || pt.table_name,
                'INTERVAL 파티션 (' || pt.interval || '): 지금 있는 파티션까지만 생성됨. 이후 범위 데이터 INSERT 는 실패. '
                || '가이드: pg_partman 으로 자동 생성하거나, 앞으로 쓸 파티션을 미리 CREATE TABLE ... PARTITION OF ... 로 생성');
      END IF;
    END IF;
  END LOOP;
END $body$;

CREATE PROCEDURE pgmover.src_oracle_catalog() LANGUAGE plpgsql AS $$
BEGIN
  CALL pgmover.ora_fetch_catalog();
  CALL pgmover.ora_normalize();
END $$;
