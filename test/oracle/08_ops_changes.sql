-- SPDX-License-Identifier: MIT
-- Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
-- =====================================================================
-- 3회차: 이관하는 며칠 동안 업무가 계속 도는 상황 (07_ops_data.sql 다음에 사용)
--   실행: bash round.sh change <1|2|3|4>      또는  sqlplus system/...@... @08_ops_changes.sql <번호>
--     1일차  신규만       주문 1000(상세 2000) / 거래 5000 / 통화로그 2000 / 회원 500
--     2일차  수정 + 삭제  회원 등급 100 / 거래 금액 10 / 주문 20건 삭제(상세 포함) / LOG_AT 이 NULL 인 로그 3
--     3일차  섞어서       1일차 신규 + 상품 설명 CLOB 5건 끝에 글자 추가 + 문자 PK 회원 삭제 1
--     4      일부러 실패  SENSOR_LOG 에 "새 날짜" -> 오라클은 INTERVAL 파티션을 자동 생성, PG 는 파티션이 없어서 실패해야 함
--   1~3 은 sync 후 소스와 같아져야 하고, 4 는 PG 에 파티션을 직접 만들어 준 뒤 다시 돌리면 같아져야 함
-- =====================================================================
SET ECHO OFF
SET FEEDBACK OFF
SET DEFINE ON
SET VERIFY OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET SQLBLANKLINES ON
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
ALTER SESSION SET CURRENT_SCHEMA = PGMIG_OPS;

DECLARE
  v_day   PLS_INTEGER := &1;
  v_seq   NUMBER;
  v_txn   NUMBER;
  v_mem   NUMBER;
  v_dt    VARCHAR2(8) := TO_CHAR(SYSDATE, 'YYYYMMDD');
  v_n     PLS_INTEGER;
  v_clob  CLOB;
  v_last  DATE;
  PROCEDURE say(p_what VARCHAR2, p_n NUMBER) IS
  BEGIN DBMS_OUTPUT.PUT_LINE('  ' || RPAD(p_what, 40) || p_n || '건'); END;
BEGIN
  IF v_day NOT IN (1, 2, 3, 4) THEN RAISE_APPLICATION_ERROR(-20001, '번호는 1~4'); END IF;

  IF v_day IN (1, 3) THEN
    SELECT MAX(ORDER_SEQ) INTO v_seq FROM ORDER_HDR;
    SELECT MAX(TXN_ID) INTO v_txn FROM TXN;
    SELECT MAX(TO_NUMBER(SUBSTR(MEMBER_NO, 2))) INTO v_mem FROM MEMBER;
    INSERT INTO MEMBER (MEMBER_NO, NAME, PHONE, JOIN_DT)
    SELECT 'M' || LPAD(v_mem + LEVEL, 9, '0'), '신규회원', '010-0000-0000', SYSDATE FROM DUAL CONNECT BY LEVEL <= 500;
    say('MEMBER 신규', SQL%ROWCOUNT);
    INSERT INTO ORDER_HDR (ORDER_DT, ORDER_SEQ, MEMBER_NO, STATUS, AMT, MEMO, REG_AT)
    SELECT v_dt, v_seq + LEVEL, 'M' || LPAD(v_mem + MOD(LEVEL, 400) + 1, 9, '0'), '01', LEVEL, v_day || '일차 신규', SYSTIMESTAMP
      FROM DUAL CONNECT BY LEVEL <= 1000;
    say('ORDER_HDR 신규', SQL%ROWCOUNT);
    INSERT INTO ORDER_DTL
    SELECT h.ORDER_DT, h.ORDER_SEQ, k.l, MOD(h.ORDER_SEQ, 3000) + 1, 1, 100
      FROM ORDER_HDR h, (SELECT LEVEL l FROM DUAL CONNECT BY LEVEL <= 2) k WHERE h.ORDER_SEQ > v_seq;
    say('ORDER_DTL 신규', SQL%ROWCOUNT);
    INSERT INTO TXN
    SELECT v_txn + LEVEL, SYSTIMESTAMP, MOD(LEVEL, 100000) + 1, 'NEW', LEVEL / 100, v_day || '일차 거래' FROM DUAL CONNECT BY LEVEL <= 5000;
    say('TXN 신규', SQL%ROWCOUNT);
    INSERT INTO CALL_LOG
    SELECT (SELECT MAX(LOG_AT) FROM CALL_LOG) + NUMTODSINTERVAL(LEVEL, 'SECOND'), '01000000000', LEVEL, 'NEW', v_day || '일차 로그'
      FROM DUAL CONNECT BY LEVEL <= 2000;
    say('CALL_LOG 신규', SQL%ROWCOUNT);
  END IF;

  IF v_day = 2 THEN
    UPDATE MEMBER SET GRADE = 'VIP', POINT = POINT + 1 WHERE MOD(TO_NUMBER(SUBSTR(MEMBER_NO, 2)), 2000) = 7 AND ROWNUM <= 100;
    say('MEMBER 수정', SQL%ROWCOUNT);
    UPDATE TXN SET AMT = AMT + 0.01 WHERE TXN_ID IN (1, 1000, 77777, 123456, 200000, 333333, 500000, 777777, 999999, 1200000);
    say('TXN 수정 (0.01원)', SQL%ROWCOUNT);
    DELETE FROM ORDER_HDR WHERE ORDER_SEQ BETWEEN 5001 AND 5020;
    say('ORDER_HDR 삭제 (상세 CASCADE)', SQL%ROWCOUNT);
    INSERT INTO CALL_LOG (LOG_AT, CALLER, MSG) SELECT NULL, '0100000000' || LEVEL, '시각 없음' FROM DUAL CONNECT BY LEVEL <= 3;
    say('CALL_LOG 시각 NULL', SQL%ROWCOUNT);
  END IF;

  IF v_day = 3 THEN
    v_n := 0;
    FOR r IN (SELECT PRODUCT_ID FROM PRODUCT WHERE PRODUCT_ID IN (101, 777, 1501, 2222, 2999)) LOOP
      SELECT DETAIL INTO v_clob FROM PRODUCT WHERE PRODUCT_ID = r.PRODUCT_ID FOR UPDATE;
      DBMS_LOB.WRITEAPPEND(v_clob, 2, '끝!');
      v_n := v_n + 1;
    END LOOP;
    say('PRODUCT CLOB 끝 2글자 추가', v_n);
    -- 이력이 있는 회원은 FK 때문에 못 지우므로 이관 기간에 새로 생긴 회원 중 주문 없는 마지막 1명
    DELETE FROM MEMBER WHERE MEMBER_NO = (
      SELECT MAX(m.MEMBER_NO) FROM MEMBER m
       WHERE NOT EXISTS (SELECT 1 FROM ORDER_HDR h WHERE h.MEMBER_NO = m.MEMBER_NO)
         AND NOT EXISTS (SELECT 1 FROM PGMIG_HIST.MEMBER_HIST x WHERE x.MEMBER_NO = m.MEMBER_NO));
    say('MEMBER 삭제', SQL%ROWCOUNT);
  END IF;

  IF v_day = 4 THEN
    SELECT TRUNC(MAX(MEASURED_AT)) + 1 INTO v_last FROM SENSOR_LOG;
    INSERT INTO SENSOR_LOG SELECT LEVEL, v_last, 1 FROM DUAL CONNECT BY LEVEL <= 100;
    say('SENSOR_LOG 새 날짜 ' || TO_CHAR(v_last, 'YYYY-MM-DD'), SQL%ROWCOUNT);
  END IF;
  COMMIT;
END;
/

PROMPT == 지금 오라클 건수 (sync 후 PG 건수와 비교)
COLUMN t FORMAT A14
SELECT 'MEMBER' t, COUNT(*) cnt FROM MEMBER
UNION ALL SELECT 'ORDER_HDR', COUNT(*) FROM ORDER_HDR
UNION ALL SELECT 'ORDER_DTL', COUNT(*) FROM ORDER_DTL
UNION ALL SELECT 'TXN', COUNT(*) FROM TXN
UNION ALL SELECT 'CALL_LOG', COUNT(*) FROM CALL_LOG
UNION ALL SELECT 'SENSOR_LOG', COUNT(*) FROM SENSOR_LOG;
ALTER SESSION SET CURRENT_SCHEMA = SYSTEM;
