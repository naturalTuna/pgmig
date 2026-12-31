-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmig
-- 변환 결과를 실행한 값이 오라클 규칙대로인지. 기대값은 오라클 문서의 규칙으로 손으로 계산한 것
CREATE SCHEMA s; SET search_path = s, public;
CREATE TABLE emp (empno int, ename varchar(20), job varchar(20), sal numeric(10,2), comm numeric(10,2), deptno int, hiredate timestamp(0), fired timestamp(0), st char(2));
INSERT INTO emp VALUES (1,'KIM','DEV',1000.50,NULL,10,'2024-01-31 09:30:00','2024-02-02 21:30:00','A'),
                       (2,'LEE',NULL,2000,0.5,20,'2024-02-29 00:00:00',NULL,'B'),
                       (3,'PARK','DBA',1500,100,NULL,'2023-02-28 13:00:00','2023-03-01 13:00:00',NULL),
                       (4,NULL,'DEV',900,NULL,30,'2024-05-15 10:00:00','2024-05-15 22:00:00','A');
CREATE TABLE dept (deptno int, dname varchar(20), loc varchar(20));
INSERT INTO dept VALUES (10,'개발','서울'),(20,'영업','부산'),(40,'인사','서울');
CREATE TABLE loc (loc varchar(20), zip int); INSERT INTO loc VALUES ('서울',1);
CREATE TABLE pgmig.oc_coltypes AS SELECT '{"empno":"int","ename":"str","job":"str","sal":"dec","comm":"dec","deptno":"int","hiredate":"date","fired":"date","st":"str","dname":"str","loc":"str","zip":"int"}'::jsonb AS types;
INSERT INTO pgmig.config VALUES ('schemas', 'S') ON CONFLICT DO NOTHING;

CREATE TABLE t (id serial, name text, ora text, want text);
INSERT INTO t (name, ora, want) VALUES
('DECODE', $$SELECT DECODE(ST, 'A', 'x', 'B', 'y', 'z') FROM EMP ORDER BY EMPNO$$, 'x,y,z,x'),
('DECODE NULL=NULL', $$SELECT DECODE(JOB, NULL, 'none', 'DEV', 'd') FROM EMP ORDER BY EMPNO$$, 'd,none,<null>,d'),
('DECODE 컬럼끼리', $$SELECT DECODE(COMM, COMM, 1, 0) FROM EMP ORDER BY EMPNO$$, '1,1,1,1'),
('DECODE 중첩', $$SELECT DECODE(DEPTNO, 10, DECODE(ST, 'A', 'aa', 'bb'), 'cc') FROM EMP ORDER BY EMPNO$$, 'aa,cc,cc,cc'),
('NVL2', $$SELECT NVL2(COMM, 'Y', 'N') FROM EMP ORDER BY EMPNO$$, 'N,Y,Y,N'),
('NVL 안의 빈 문자열', $$SELECT NVL(ENAME, '') FROM EMP ORDER BY EMPNO$$, 'KIM,LEE,PARK,<null>'),
('|| 와 NULL', $$SELECT ENAME || '/' || JOB FROM EMP ORDER BY EMPNO$$, 'KIM/DEV,LEE/,PARK/DBA,/DEV'),
('|| 전부 NULL 이면 NULL', $$SELECT JOB || NULL FROM EMP WHERE EMPNO = 2$$, '<null>'),
('|| 숫자 표기', $$SELECT 'a' || SAL || 'b' || COMM FROM EMP ORDER BY EMPNO$$, 'a1000.5b,a2000b.5,a1500b100,a900b'),
('|| 식', $$SELECT SAL * 2 || '원' FROM EMP WHERE EMPNO = 2$$, '4000원'),
('리터럴 안의 || 와 키워드', $$SELECT 'a||b DECODE(1,2) ROWNUM (+)' FROM EMP WHERE EMPNO = 1$$, 'a||b DECODE(1,2) ROWNUM (+)'),
('q 인용', $$SELECT q'[it's]' || N'가' FROM EMP WHERE EMPNO = 1$$, 'it''s가'),
('ADD_MONTHS 월말', $$SELECT TO_CHAR(ADD_MONTHS(HIREDATE, 1), 'YYYY-MM-DD HH24:MI') FROM EMP ORDER BY EMPNO$$, '2024-02-29 09:30,2024-03-31 00:00,2023-03-31 13:00,2024-06-15 10:00'),
('ADD_MONTHS 음수', $$SELECT TO_CHAR(ADD_MONTHS(HIREDATE, -12), 'YYYY-MM-DD') FROM EMP ORDER BY EMPNO$$, '2023-01-31,2023-02-28,2022-02-28,2023-05-15'),
('LAST_DAY', $$SELECT TO_CHAR(LAST_DAY(HIREDATE), 'YYYY-MM-DD HH24:MI') FROM EMP ORDER BY EMPNO$$, '2024-01-31 09:30,2024-02-29 00:00,2023-02-28 13:00,2024-05-31 10:00'),
('TRUNC 날짜', $$SELECT TO_CHAR(TRUNC(HIREDATE), 'YYYY-MM-DD HH24:MI') FROM EMP WHERE EMPNO = 1$$, '2024-01-31 00:00'),
('TRUNC 날짜 MM', $$SELECT TO_CHAR(TRUNC(e.HIREDATE, 'MM'), 'YYYY-MM-DD') FROM EMP e WHERE e.EMPNO = 4$$, '2024-05-01'),
('TRUNC 숫자', $$SELECT TRUNC(SAL), TRUNC(SAL, 1) FROM EMP WHERE EMPNO = 1$$, '1000|1000.5'),
('날짜 + 숫자', $$SELECT TO_CHAR(HIREDATE + 1, 'MM-DD'), TO_CHAR(HIREDATE - 7, 'MM-DD'), TO_CHAR(HIREDATE + 1/24, 'HH24:MI:SS') FROM EMP WHERE EMPNO = 1$$, '02-01|01-24|10:30:00'),
('날짜 + 1 - 1/86400', $$SELECT TO_CHAR(TRUNC(HIREDATE) + 1 - 1/86400, 'MM-DD HH24:MI:SS') FROM EMP WHERE EMPNO = 1$$, '01-31 23:59:59'),
('날짜 - 날짜', $$SELECT ROUND(FIRED - HIREDATE, 2) FROM EMP ORDER BY EMPNO$$, '2.50,<null>,1.00,0.50'),
('날짜 차이 비교', $$SELECT EMPNO FROM EMP WHERE FIRED - HIREDATE > 1 ORDER BY EMPNO$$, '1'),
('SYSDATE - 컬럼', $$SELECT COUNT(*) FROM EMP WHERE SYSDATE - HIREDATE > 30$$, '4'),
('TO_DATE 시분초 유지', $$SELECT TO_CHAR(TO_DATE('2024-01-02 03:04:05', 'YYYY-MM-DD HH24:MI:SS'), 'HH24:MI:SS') FROM DUAL$$, '03:04:05'),
('DATE 리터럴 + 숫자', $$SELECT TO_CHAR(DATE '2024-02-28' + 1.5, 'YYYY-MM-DD HH24') FROM DUAL$$, '2024-02-29 12'),
('CAST AS DATE', $$SELECT TO_CHAR(CAST(HIREDATE AS DATE), 'HH24:MI') FROM EMP WHERE EMPNO = 1$$, '09:30'),
('CAST AS NUMBER', $$SELECT CAST('12.345' AS NUMBER(5,2)) FROM DUAL$$, '12.35'),
('정수 나눗셈', $$SELECT DEPTNO / 4, EMPNO / 2 FROM EMP WHERE EMPNO = 1$$, '2.5|0.5'),
('SUBSTR 음수', $$SELECT SUBSTR(ENAME, -2), SUBSTR(ENAME, -3, 1), SUBSTR(ENAME, -4) FROM EMP WHERE EMPNO = 1$$, 'IM|K|<null>'),
('SUBSTR 0', $$SELECT SUBSTR(ENAME, 0, 2) FROM EMP WHERE EMPNO = 1$$, 'KI'),
('SUBSTR 범위 밖은 NULL', $$SELECT NVL(SUBSTR(ENAME, 10), 'none') FROM EMP WHERE EMPNO = 1$$, 'none'),
('INSTR', $$SELECT INSTR(ENAME, 'A') FROM EMP ORDER BY EMPNO$$, '0,0,2,<null>'),
('REPLACE 2개', $$SELECT REPLACE(ENAME, 'K') FROM EMP ORDER BY EMPNO$$, 'IM,LEE,PAR,<null>'),
('REPLACE 빈 문자열', $$SELECT REPLACE(ENAME, 'KIM', '') FROM EMP WHERE EMPNO = 1$$, '<null>'),
('GREATEST NULL', $$SELECT GREATEST(SAL, COMM) FROM EMP ORDER BY EMPNO$$, '<null>,2000.00,1500.00,<null>'),
('TO_CHAR 숫자', $$SELECT TO_CHAR(COMM), TO_CHAR(EMPNO) FROM EMP ORDER BY EMPNO$$, '<null>|1,.5|2,100|3,<null>|4'),
('TO_NUMBER', $$SELECT TO_NUMBER('12.5') + 1 FROM DUAL$$, '13.5'),
('LPAD 숫자', $$SELECT LPAD(EMPNO, 3, '0') FROM EMP WHERE EMPNO = 1$$, '001'),
('LISTAGG', $$SELECT LISTAGG(ENAME, ',') WITHIN GROUP (ORDER BY EMPNO DESC) FROM EMP$$, 'PARK,LEE,KIM'),
('LISTAGG 구분자 없음, 숫자', $$SELECT LISTAGG(COMM) WITHIN GROUP (ORDER BY EMPNO) FROM EMP$$, '.5100'),
('ROWNUM', $$SELECT EMPNO FROM (SELECT EMPNO FROM EMP ORDER BY SAL DESC) WHERE ROWNUM <= 2$$, '2,3'),
('ROWNUM < 와 조건', $$SELECT EMPNO FROM (SELECT * FROM EMP ORDER BY EMPNO) WHERE ST = 'A' AND ROWNUM < 2$$, '1'),
('ROWNUM 번호', $$SELECT RN, EMPNO FROM (SELECT ROWNUM RN, x.* FROM (SELECT EMPNO FROM EMP ORDER BY SAL) x WHERE ROWNUM <= 3) WHERE RN >= 2 ORDER BY RN$$, '2|1,3|3'),
('(+) 하나', $$SELECT e.EMPNO, d.DNAME FROM EMP e, DEPT d WHERE e.DEPTNO = d.DEPTNO(+) ORDER BY e.EMPNO$$, '1|개발,2|영업,3|<null>,4|<null>'),
('(+) 상수 조건', $$SELECT e.EMPNO, d.DNAME FROM EMP e, DEPT d WHERE e.DEPTNO = d.DEPTNO(+) AND d.LOC(+) = '서울' AND e.EMPNO < 4 ORDER BY e.EMPNO$$, '1|개발,2|<null>,3|<null>'),
('(+) 연쇄', $$SELECT e.EMPNO, l.ZIP FROM LOC l, DEPT d, EMP e WHERE d.LOC = l.LOC(+) AND e.DEPTNO = d.DEPTNO (+) ORDER BY e.EMPNO$$, '1|1,2|<null>,3|<null>,4|<null>'),
('(+) 왼쪽', $$SELECT d.DNAME, e.ENAME FROM EMP e, DEPT d WHERE e.DEPTNO(+) = d.DEPTNO ORDER BY d.DEPTNO$$, '개발|KIM,영업|LEE,인사|<null>'),
('(+) 와 BETWEEN', $$SELECT COUNT(*) FROM EMP e, DEPT d WHERE e.DEPTNO = d.DEPTNO(+) AND e.EMPNO BETWEEN 1 AND 2$$, '2'),
('별칭 없는 서브쿼리', $$SELECT COUNT(*) FROM (SELECT DISTINCT JOB FROM EMP)$$, '3'),
('주석', $$SELECT /*+ INDEX(e x) */ EMPNO -- DECODE(1)
  FROM EMP WHERE EMPNO = 1$$, '1'),
('BITAND', $$SELECT BITAND(6, 3) FROM DUAL$$, '2'),
('기간 조건', $$SELECT COUNT(*) FROM EMP WHERE HIREDATE BETWEEN DATE '2024-02-29' - 30 AND DATE '2024-02-29'$$, '2'),
('SYSDATE - INTERVAL', $$SELECT COUNT(*) FROM EMP WHERE HIREDATE < SYSDATE - INTERVAL '1' DAY$$, '4'),
('NVL(날짜) 연산', $$SELECT TO_CHAR(NVL(FIRED, HIREDATE) - 1, 'MM-DD') FROM EMP ORDER BY EMPNO$$, '02-01,02-28,02-28,05-14'),
('GROUP BY 식', $$SELECT DECODE(DEPTNO, 10, 'A', 'B'), COUNT(*) FROM EMP GROUP BY DECODE(DEPTNO, 10, 'A', 'B') ORDER BY 1$$, 'A|1,B|3'),
('GROUP BY 월', $$SELECT TO_CHAR(TRUNC(HIREDATE, 'MM'), 'YYYYMM'), COUNT(*) FROM EMP GROUP BY TRUNC(HIREDATE, 'MM') ORDER BY 1$$, '202302|1,202401|1,202402|1,202405|1'),
('CTE 와 UNION', $$WITH w AS (SELECT EMPNO, NVL2(COMM, 1, 0) F FROM EMP) SELECT EMPNO FROM w WHERE F = 1 MINUS SELECT 3 FROM DUAL$$, '2'),
('스칼라 서브쿼리 + (+)', $$SELECT (SELECT COUNT(*) FROM LOC) C, d.DNAME FROM EMP e, DEPT d WHERE NVL(d.LOC(+), 'x') <> '부산' AND e.DEPTNO = d.DEPTNO(+) ORDER BY e.EMPNO$$, '1|개발,1|<null>,1|<null>,1|<null>'),
('인라인 뷰 (+)', $$SELECT e.EMPNO, q.CNT FROM EMP e, (SELECT DEPTNO, COUNT(*) CNT FROM DEPT GROUP BY DEPTNO) q WHERE e.DEPTNO = q.DEPTNO(+) ORDER BY e.EMPNO$$, '1|1,2|1,3|<null>,4|<null>'),
('CASE 안의 AND', $$SELECT COUNT(*) FROM EMP e, DEPT d WHERE e.DEPTNO = d.DEPTNO(+) AND CASE WHEN e.EMPNO = 1 AND d.LOC = '서울' THEN 1 ELSE 0 END = 1$$, '1'),
('EXTRACT 와 TRIM(FROM)', $$SELECT EXTRACT(YEAR FROM HIREDATE), TRIM(BOTH 'K' FROM ENAME) FROM EMP WHERE EMPNO = 1$$, '2024|IM'),
('CONCAT', $$SELECT CONCAT(ENAME, JOB) FROM EMP ORDER BY EMPNO$$, 'KIMDEV,LEE,PARKDBA,DEV'),
('한글 이름', $$SELECT 가.직원번호 / 2 결과 FROM (SELECT EMPNO 직원번호 FROM EMP) 가 WHERE 가.직원번호 = 1$$, '0.5'),
('윈도 함수', $$SELECT EMPNO, SUM(SAL) OVER (ORDER BY EMPNO) / 2 FROM EMP WHERE EMPNO <= 2$$, '1|500.25,2|1500.25');

-- 일부러 안 바꾸는 것 (생성 실패 -> 수동). 조용히 다른 결과가 나오면 안 됨
CREATE TABLE nt (name text, ora text);
INSERT INTO nt VALUES
('같은 블록의 ORDER BY + ROWNUM', $$SELECT EMPNO FROM EMP WHERE ROWNUM <= 2 ORDER BY SAL$$),
('집계 + ROWNUM', $$SELECT COUNT(*) FROM EMP WHERE ROWNUM <= 2$$),
('OR 안의 (+)', $$SELECT 1 FROM EMP e, DEPT d WHERE e.DEPTNO = d.DEPTNO(+) OR e.EMPNO = 1$$),
('별칭 없는 (+)', $$SELECT 1 FROM EMP, DEPT WHERE EMPNO = ZIP(+)$$),
('CONNECT BY', $$SELECT EMPNO FROM EMP CONNECT BY PRIOR EMPNO = DEPTNO$$),
('TO_DATE RR', $$SELECT TO_DATE('24-01-01', 'RR-MM-DD') FROM DUAL$$),
('TO_DATE 형식 없음', $$SELECT TO_DATE('2024-01-01') FROM DUAL$$),
('타입 모르는 컬럼의 날짜 TRUNC', $$SELECT TRUNC(H) FROM (SELECT HIREDATE H FROM EMP)$$),
('INSTR 3번째 인자', $$SELECT INSTR(ENAME, 'A', -1) FROM EMP$$),
('MONTHS_BETWEEN', $$SELECT MONTHS_BETWEEN(HIREDATE, FIRED) FROM EMP$$);

-- 컬럼 순서를 지키려고 row 를 배열로
CREATE FUNCTION run2(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE cols text; o text; n int;
BEGIN
  -- 실제 이관처럼 컬럼 목록을 붙여서 생성 (컬럼 수는 3 -> 1 로 시도)
  FOR n IN REVERSE 3 .. 1 LOOP
    BEGIN
      EXECUTE format('CREATE TEMP VIEW tv (%s) AS %s', (SELECT string_agg('c' || g, ', ') FROM generate_series(1, n) g), q);
      EXIT;
    EXCEPTION WHEN syntax_error THEN
      IF SQLERRM NOT LIKE '%more column names than columns%' OR n = 1 THEN RAISE; END IF;
    END;
  END LOOP;
  SELECT string_agg(format('coalesce(%I::text, ''<null>'')', attname), ' || ''|'' || ' ORDER BY attnum) INTO cols FROM pg_attribute WHERE attrelid = 'tv'::regclass AND attnum > 0;
  EXECUTE format('SELECT string_agg(%s, '','') FROM tv', cols) INTO o;
  DROP VIEW tv;
  RETURN o;
END $$;
DO $$
DECLARE r record; c text; got text; ok int := 0; bad int := 0;
BEGIN
  FOR r IN SELECT * FROM t ORDER BY id LOOP
    c := pgmig.ora_view_text(r.ora);
    BEGIN got := run2(c); EXCEPTION WHEN OTHERS THEN got := 'ERROR ' || SQLERRM; END;
    -- 숫자는 표기(2.50 / 2.5)가 아니라 값으로
    IF got = r.want OR regexp_replace(got, '(\.\d*?)0+(?=$|[|,])', '\1', 'g') IN (regexp_replace(r.want, '(\.\d*?)0+(?=$|[|,])', '\1', 'g'), r.want)
       OR regexp_replace(regexp_replace(got, '(\.\d*?)0+(?=$|[|,])', '\1', 'g'), '\.(?=$|[|,])', '', 'g') = regexp_replace(regexp_replace(r.want, '(\.\d*?)0+(?=$|[|,])', '\1', 'g'), '\.(?=$|[|,])', '', 'g') THEN ok := ok + 1;
    ELSE bad := bad + 1; RAISE WARNING E'[FAIL] %\n  원문 %\n  변환 %\n  기대 %\n  실제 %', r.name, r.ora, c, r.want, got; END IF;
  END LOOP;
  FOR r IN SELECT * FROM nt LOOP
    c := pgmig.ora_view_text(r.ora);
    BEGIN got := coalesce(run2(c), '<null>'); bad := bad + 1; RAISE WARNING E'[FAIL] 실패해야 하는데 실행됨: %\n  변환 %\n  결과 %', r.name, c, got;
    EXCEPTION WHEN OTHERS THEN ok := ok + 1; END;
  END LOOP;
  RAISE WARNING '변환 점검: PASS % / FAIL %', ok, bad;
  IF bad > 0 THEN RAISE EXCEPTION '변환 점검 실패'; END IF;
END $$;
