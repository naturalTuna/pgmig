pgmig v1.1.0 - FDW 기반 anyDB -> PostgreSQL 마이그레이션 툴
=====================================================================

target PostgreSQL 에 FDW 를 잠깐 설치해서 데이터를 끌어오고,
청크 단위로 정합성을 검증한 뒤, 툴 흔적을 전부 지우는 방식.

  설치(install) -> 이관(data) -> 검증(verify) -> 삭제(cleanup)

- target PostgreSQL: 15 ~ 19 (EOL 된 14 이하는 테스트하지 않음)
- 실행에 필요한 것: bash, psql 뿐 (python/perl 의존성 없음 -> 폐쇄망에 그대로 반입)
  오라클 소스면 PG 서버에 oracle_fdw 도 필요 -> fdw/ 스크립트로 준비 (2장)
- 로직은 전부 target DB 안의 pgmig 스키마(PL/pgSQL)에 들어감 -> cleanup 하면 같이 사라짐
- 소스 종류별 차이는 sql/src_<type>.sql 플러그인으로 분리
    oracle   : 실사용 대상 (oracle_fdw). Oracle 19c -> PostgreSQL 18 로 검증 (7장)
    postgres : selftest 용 (postgres_fdw)
- 자동으로 못 하는 건 "시도 -> 실패 -> 리포트에 원인/가이드/고칠 SQL" 로 넘김


1. 구성
---------------------------------------------------------------------
pgmig.sh                        CLI
CHANGELOG.txt                   버전별 변경 내역
manifest.json                   지원 PG 범위, 필요한 rpm (pg_project 의 pg_download.sh 가 읽음)
conf/pgmig.conf.example         설정 예시
conf/pgmig.conf.oracle-test, .bench, .round3   오라클 테스트 1 / 2 / 3회차용 설정
sql/core.sql                    공통부 (DDL 큐, 청크 태스크, 이관/검증 워커, diff, 수동 가이드)
sql/src_oracle.sql              Oracle 플러그인 (딕셔너리 수집, 타입/식/파티션/뷰 변환)
sql/src_postgres.sql            PostgreSQL 플러그인 (selftest 용)
fdw/                            oracle_fdw + Instant Client 받기 / 빌드 / 제거
test/fdw/run_fdw.sh             fdw/ 스크립트 점검 (가짜 Instant Client 사용)
test/selftest.sh                PG->PG 로 코어 흐름(이관/검증/불일치/재이관/삭제) 점검
test/mock_oracle/               오라클 없이 오라클 플러그인 변환 로직 점검 (가짜 딕셔너리)
test/convert/                   오라클 SQL -> PostgreSQL 변환 점검 (변환한 문장을 실행해서 값으로 확인)
test/oracle/                    실제 오라클로 하는 테스트 (데이터 생성 스크립트, 시나리오, 결과 확인)
                                -> test/oracle/ROUNDS.txt 부터 읽을 것 (README_TEST.txt 는 1회차 상세)
test/oracle/ROUNDS.txt          실제 오라클 테스트 3회차 진행법 (round.sh 로 지우고 넣고 확인)
bench/RESULT_oracle_xe.txt      11g / KO16MSWIN949 / 21c 자동 테스트 결과
bench/RESULT_oracle19c.txt      실제 오라클 19c 실측 결과 (3회차 전체 + ora2pg 비교)
test/oracle/05,06 + bench/      실제 오라클로 다른 툴(ora2pg 등)과 속도·정확도 비교
                                (비교용 데이터, 툴과 무관한 지문 채점기) -> bench/ORACLE_BENCH_GUIDE.txt


2. 사전 준비 (Oracle 소스)
---------------------------------------------------------------------
[pgmig 받기]
  https://github.com/naturalTuna/pgmig/releases 에서 pgmig-<버전>.tar.gz 와 .sha256 을 받아 같은 폴더에 두고
    sha256sum -c pgmig-<버전>.tar.gz.sha256 && tar xzf pgmig-<버전>.tar.gz
  버전을 올릴 때: SQL 은 install 때 DB 안에 설치되므로 파일만 바꾸면 적용되지 않음
    -> 진행 중인 이관은 쓰던 버전으로 끝내고, 새 이관(새 DB 또는 cleanup 후 install)부터 새 버전 사용

[target PG 서버]
  oracle_fdw 와 Oracle Instant Client 가 필요. fdw/ 스크립트로 준비 (이미 설치돼 있으면 그대로 쓰면 됨)
    1) 인터넷 되는 서버:  bash fdw/download.sh                 (소스가 11.2 ~ 18c 면 --client 19)
                          -> pgmig_fdw/ 폴더 생성. 통째로 PG 서버에 옮김
    2) PG 서버:           bash pgmig_fdw/build.sh --pg-config <PG설치경로>/bin/pg_config
    3) 다 끝나고 제거:    pgmig.sh cleanup 후  bash pgmig_fdw/remove.sh --pg-config <PG설치경로>/bin/pg_config
  - PG 서버에 필요한 것: gcc make unzip libaio (--client 19 는 libnsl 도), PG 헤더와 pg_config
  - Instant Client 는 PG 라이브러리 폴더 안에 설치하고 경로를 oracle_fdw.so 에 기록
    -> LD_LIBRARY_PATH / ldconfig 설정, PG 재시작 필요 없음
  - Instant Client 는 Oracle 라이선스에 동의해야 받을 수 있음. 외부에 전달하려면 재배포 조건을 먼저 확인할 것
  - HA 구성이면: 스탠바이 붙이기 전에 프라이머리 단독으로 이관하는 게 제일 단순.
    이미 HA 라면 전 노드에 oracle_fdw 를 설치해 둘 것

[Oracle 접속 계정] (예: test/oracle/01_oracle_testdata.sql 의 PGMIG_READER)
  - CREATE SESSION, SELECT ANY TABLE (또는 대상 테이블 SELECT)
  - SELECT ANY DICTIONARY + ORA_DICT=dba  (권장: ALL_* 뷰로는 남의 PL/SQL/시퀀스가 안 보일 수 있음)
  - ORA_USE_SCN=on 을 쓰면 FLASHBACK ANY TABLE

[target 접속 계정]
  - superuser (CREATE EXTENSION / SERVER, repair 시 session_replication_role 사용)


3. 사용법
---------------------------------------------------------------------
  cp conf/pgmig.conf.example conf/pgmig.conf ; chmod 600 conf/pgmig.conf ; vi conf/pgmig.conf

  ./pgmig.sh install       # 확장/서버/유저매핑/pgmig 스키마 설치 + 접속 테스트
  ./pgmig.sh analyze       # 소스 딕셔너리 수집, 타입 매핑, 이슈 점검
  ./pgmig.sh report        # <- 여기서 리포트의 ERROR/WARN/MANUAL 을 먼저 읽어볼 것
  ./pgmig.sh schema        # target 테이블/파티션 생성(인덱스/제약 없이), 청크 계획
  ./pgmig.sh data          # 병렬 이관. 실패하면 원인 해결 후 다시 실행 (실패분만 재시도)
  ./pgmig.sh index         # PK/UK/인덱스/CHECK/시퀀스/default/identity/코멘트 + ANALYZE
  ./pgmig.sh verify        # 정합성 검증 (기본 full)
  ./pgmig.sh diff 12       # 불일치 청크(태스크 12)에서 어떤 PK 가 다른지
  ./pgmig.sh repair        # 불일치 청크만 삭제 후 재이관 + 재검증
  ./pgmig.sh fk            # FK 생성
  ./pgmig.sh view          # 뷰 변환 + 생성 시도 (의존 순서 자동, 실패분은 수동 가이드)
  ./pgmig.sh viewcheck     # 만든 뷰의 결과를 오라클 뷰와 비교 (건수 + 전 행 해시, 다르면 예시 행 표시)
  ./pgmig.sh report r.txt  # 최종 리포트 r.txt + 수동 작업 폴더 r_manual/
  ./pgmig.sh resolved 85   # 실패 DDL #85 를 수동으로 처리했다고 표시
  ./pgmig.sh cleanup       # 전 청크 검증 OK 일 때만 삭제됨 (최종 리포트 자동 저장)
  ./pgmig.sh sync          # 이관 기간 중 소스 변경분 반영 (4-(7) 참고)

  data / verify / repair / sync / run 에 마감 옵션:  --until 04:00 | --max-minutes 180 | --stop-before 15
  (매일 정해진 시간만 이관하는 법은 4-(7))

  한 번에:  ./pgmig.sh run    (cleanup 직전까지. 검증 실패 시 FK 전에 멈춤)
  설정은 명령마다 다시 읽음 -> conf 고치고 같은 명령 다시 실행하면 적용 (예: ORA_STRIP_ZEROS)
  index / fk / view 는 다시 실행하면 실패한 것만 재시도

순서를 index -> verify -> fk -> view -> viewcheck 로 둔 이유
  - verify/repair 가 청크 범위(PK)로 target 을 읽으므로 PK 인덱스가 먼저 있어야 빠름
  - PK/UK 생성 자체가 중복 검사 역할
  - FK 는 검증·재이관이 끝난 뒤에 거는 게 안전
  - 뷰는 테이블/다른 뷰가 다 있어야 만들어짐
  - viewcheck 는 양쪽 데이터가 같을 때만 의미가 있음 (소스를 멈춘 상태에서. SYSDATE 를 쓰는 뷰는 다를 수 있음)


3-1. 로그 / 화면 언어 / 오류 번호
---------------------------------------------------------------------
  로그      실행한 위치의 pgmig_log/pgmig_YYYYMMDD.log 에 이어서 기록. 위치는 conf 의 LOG_DIR, 끄려면 --no-log
            서버 언어와 상관없이 보이도록 항상 영어. cleanup 해도 남음
            시작·종료(종료 코드, 걸린 시간), 단계별 결과, 실패한 청크 / DDL / 뷰, SQL 오류 원문
            비밀번호와 데이터 값은 남기지 않음 (SQL 오류의 DETAIL 은 빼고, 따옴표 안의 값은 *** 로 가림)
            SQL 오류 원문은 DB 의 lc_messages 언어를 따름
  언어      로케일이 UTF-8 이면 한국어, 아니면 영어. --lang ko|en 또는 PGMIG_LANG 으로 지정 (fdw/ 스크립트는 PGMIG_LANG 만)
            리포트와 수동 작업 가이드는 한국어만 있음
  오류 번호 PGMIG-1xxx 접속·설치 환경 / 2xxx 설정·옵션 / 3xxx 이관 / 4xxx 검증 / 5xxx DDL·뷰 / 9001 SQL 오류 원문

  예)  2027-01-02 01:44:04 [2067] ERROR PGMIG-4001 2 chunks mismatched or not verified.  show rows: diff <task>   reload: repair


4. 정합성을 어떻게 보장하나
---------------------------------------------------------------------
(1) 청크 = 이관/검증/재이관의 단위
    숫자/문자 PK (복합 PK 는 선두 컬럼) 테이블은 CHUNK_ROWS 단위 범위로 쪼개고,
    SPLIT_COLS 로 지정한 테이블은 그 날짜/숫자/문자 컬럼으로 쪼개고 (아래 (7)),
    나머지는 테이블 통째로 1청크 (CHUNK_ROWS x 2 보다 크면 analyze/schema 단계에서 WARN).
    경계값은 CHUNK_SPLIT=quantile(기본) 이면 소스에서 PK 분위수(NTILE)로 정함
      -> ID 가 1~29000 + 1조 근처처럼 치우쳐도 청크 크기가 고름 (균등 분할이면 한 청크에 몰림)
      -> 소스에서 PK 를 한 번 정렬해 읽는 비용이 있음. 싫으면 CHUNK_SPLIT=uniform (문자 PK 는 항상 분위수)
    첫 청크는 하한 없음 / 마지막 청크는 상한 없음 -> 범위 밖 값 누락 없음.
    청크 조건은 FDW 가 소스로 push down 하는 형태로 만들어서 청크마다 자기 범위만 읽음.

(2) 반쪽 적재가 남지 않음
    청크 INSERT 와 "done" 기록이 한 트랜잭션. 세션이 죽으면 그 청크는 통째로 롤백되고
    다음 data 실행 때 다시 적재됨. 중복 적재도 생기지 않음.

(3) 검증
    count : 청크별 건수 비교. 소스 건수는 소스 DB 에서 직접 count (빠름)
    full  : 청크별 건수 + 전 컬럼 행 해시 합 비교. 소스를 한 번 더 읽음 (느리지만 값 변조까지 잡음)
    불일치 청크는 diff 로 PK 단위 확인, repair 로 그 청크만 재이관.

(4) 조용히 바뀌는 데이터가 없게
    - 길이 초과, 0x00 문자, LONG 길이 초과 등은 잘라서 넣지 않고 청크 실패로 멈춤
      (0x00 은 ORA_STRIP_ZEROS=on 으로 명시적으로 켰을 때만 제거)
    - FLOAT -> numeric, NUMBER(정밀도 없음) -> numeric : 손실 없는 쪽으로 매핑
    - TIMESTAMP(7~9) 처럼 손실이 불가피한 건 analyze 에서 WARN 으로 미리 알림
    - target 에 같은 이름 테이블이 있으면 덮어쓰지 않고 중단

(5) cleanup 게이트
    적재 미완료/미검증/불일치 청크가 하나라도 있으면 삭제 거부 (--force 로만 무시).

(6) 소스가 살아 있는 상태에서 이관할 때
    기본은 "소스 서비스 중지 후 이관" 전제. 청크마다 읽는 시점이 다르기 때문.
    Oracle 은 ORA_USE_SCN=on 으로 모든 청크/검증을 같은 SCN 시점으로 읽을 수 있음(flashback query).
    단 undo 보존 기간 안에 끝나야 하고(ORA-01555), 그 시점 이후 변경분은 이 툴이 따라가지 않음(CDC 아님).
    며칠에 걸쳐 나눠 이관하면서 소스가 계속 바뀌는 경우는 (7) 의 sync 로 따라잡음.

(7) 큰 테이블을 매일 정해진 시간씩 나눠 이관 (예: 매일 01:00~04:00, 몇 주간)
    [마감 시각 graceful stop]
      ./pgmig.sh data --until 04:00                 04:00 마감 (지난 시각이면 다음 날 04:00)
      ./pgmig.sh data --max-minutes 180             지금부터 3시간
      conf 로 고정: UNTIL=04:00 / MAX_MINUTES=180, STOP_BEFORE_MIN=15
      - 마감 STOP_BEFORE_MIN 분 전(기본 10)부터는 새 청크를 시작하지 않음
      - 그 테이블 청크 평균 소요시간 안에 마감 전까지 못 끝낼 청크도 시작하지 않음
        (긴 청크는 건너뛰고, 남은 시간에 끝낼 수 있는 다른 테이블의 짧은 청크는 계속)
      - 진행 중인 청크는 끝까지 적재 후 커밋 -> 반쪽 적재 없음. 남은 청크는 다음 실행에서 이어서
      - 종료 코드 3 = 마감으로 멈춤(남은 작업 있음). cron 에서 실패(1)와 구분 가능
      - 청크 하나가 마감 여유(STOP_BEFORE_MIN)보다 오래 걸리면 마감을 넘길 수 있음
        -> status 의 "청크 평균(초)" 보고 CHUNK_ROWS 를 줄이거나 STOP_BEFORE_MIN 을 늘릴 것
      - status 에 남은 청크 / 청크 평균 소요 / 남은 적재 예상 시간(분) 표시
      cron 예)  0 1 * * * cd /opt/pgmig && ./pgmig.sh data --until 04:00 >> data_$(date +\%m\%d).log 2>&1

    [PK 로 나눌 수 없는 큰 테이블: 분할 컬럼 지정]   (PK 없음, 한글로 시작하는 문자 PK, NVARCHAR2 PK 등)
      SPLIT_COLS='HR.ACCESS_LOG:LOG_TIME,HR.EVENTS:SEQ_NO'     (SCHEMA.TABLE:컬럼, 소스 이름 기준)
      - 숫자 / 문자 / DATE / TIMESTAMP 컬럼. 유일할 필요 없음, NULL 있어도 됨 (NULL 행은 첫 청크에 포함)
      - 경계는 PK 와 같은 방식 (분위수, 첫 청크 하한 / 마지막 청크 상한 없음 -> 누락 없음)
      - PK 가 있는 테이블에 지정하면 PK 대신 그 컬럼으로 분할
      - schema(청크 계획) 전에 설정. 이미 계획된 테이블은 다시 계획하지 않음
      - 날짜 경계는 UTC epoch 로 계산해서 양쪽에 같은 시각 리터럴로 보냄
        (오라클 DATE 컬럼은 TO_DATE 로 보내 인덱스를 탈 수 있게. 19c 실행 계획으로 확인.
         청크 하나가 테이블의 큰 비율이면 오라클이 비용상 풀스캔을 고를 수 있음)
      - 소스에 그 컬럼 인덱스가 없으면 청크마다 소스 풀스캔. 대형이면 인덱스 있는 컬럼을 고를 것
      - target 에도 그 컬럼 인덱스가 없으면 verify/sync 가 청크마다 target 풀스캔
        -> 오래 걸리면 target 에 임시 인덱스를 만들어 두고 끝나고 지울 것 (PK 가 아니므로 index 단계에서 안 만들어짐)
      - 행이 다른 청크로 옮겨가는 UPDATE(분할 컬럼 값 변경)도 sync 의 verify/redo 가 양쪽 청크를 다 맞춤

    [이관 기간 중 소스 변경분: sync]
      ./pgmig.sh sync [--until 04:00]
        1) 범위 밖 신규 행: 적재가 끝난 마지막 청크(상한 없음)를 "target 에 적재된 최대값 다음"에서 닫고,
           그 뒤를 새 청크로 추가 (신규 행이 많으면 CHUNK_ROWS 단위로 여러 개)
           -> 신규 행만 가져옴 (마지막 청크 전체를 다시 넣지 않음). 문자 컬럼으로 나눈 테이블은 제외 -> 4) 로 반영
        2) 대기 청크 적재 (신규 청크 + 전날 마감으로 못 한 청크)
        3) 전 청크 재검증 (VERIFY_MODE, full 권장) — 검증한 지 오래된 청크부터.
           마감에 걸려도 다음 sync 가 이어서 돌므로 며칠에 걸쳐 한 바퀴 돎
        4) 불일치 청크(기존 범위 안의 UPDATE / DELETE / 늦게 들어온 작은 ID) 만 삭제 후 재이관 -> 재검증
      ORA_USE_SCN=on 이면 sync 할 때마다 새 SCN 으로 다시 읽음 (ORA_SCN 을 conf 에 고정했으면 그대로)

    [권장 운영 순서]
      1일차      install -> analyze -> report 확인 -> schema
      매일       data --until 04:00                     (적재 끝날 때까지. 종료 코드 3 이면 내일 계속)
      적재 완료  index                                   (PK 가 있어야 verify/sync 가 빠름)
      매일       sync --until 04:00                     (선택: 변경분을 미리 따라가서 컷오버 시간 단축)
      컷오버     소스 서비스 중지 -> sync (마감 없이)      -> 종료 코드 0 = 전 청크가 멈춘 소스와 일치
                 -> fk -> view -> viewcheck -> report -> cleanup
      * 컷오버 다운타임 = 마지막 sync 시간 (신규 범위 적재 + 전 청크 full 검증 + 불일치 재이관)
        full 검증은 소스를 전부 다시 읽으므로, 대형 DB 면 그 시간을 미리 재 볼 것
      * 기존 범위 안의 변경은 "검증 -> 청크 통째로 재이관" 이라 변경이 고르게 퍼진 테이블은 재이관량이 큼
        (행 단위 CDC 가 아님). 그런 테이블은 컷오버 때 한 번에 처리하는 게 나음

한계 (알고 쓸 것)
    - full 검증은 "FDW 가 읽어준 값" 끼리 비교함. 즉 적재 누락/중복/변조는 잡지만,
      FDW 의 타입 변환 자체가 틀린 경우(예: 문자셋 변환)는 같은 값으로 보임
      -> 그래서 오라클이 직접 계산한 컬럼별 해시/합계와 비교하는 채점기를 따로 둠
         (test/oracle/06_bench_fingerprint.sql + bench/fingerprint_pg.sql, FP_OWNERS 만 바꾸면 실제 스키마에도 사용 가능)
         11g 이거나 문자셋이 AL32UTF8 이 아니면 먼저 SYSDBA 로 GRANT EXECUTE ON SYS.DBMS_CRYPTO TO SYSTEM WITH GRANT OPTION
         19c(AL32UTF8) 테스트 데이터에서는 한글/이모지/LOB/숫자 경계값 모두 일치. 다른 문자셋의 소스는 꼭 채점해 볼 것
    - 소스가 AL32UTF8 이 아닐 때(KO16MSWIN949 등): NCHAR/NVARCHAR2 는 install 이 oracle_fdw 의 nchar 옵션을 켜서 따로 변환함
      (ORA_NCHAR=auto). 끄면 그 문자셋에 없는 글자가 에러 없이 바뀌고, verify 는 양쪽을 같은 값으로 봐서 못 잡음
    - PK 없는 테이블은 diff 불가. 청크 분할은 SPLIT_COLS 로 컬럼을 지정했을 때만 (아니면 통째로 이관·검증·재이관)
    - 문자 PK(VARCHAR2/CHAR)는 양쪽 모두 바이트 순서로 비교해서 나눔. 경계값은 ASCII 만 사용
      한글로만 시작하는 PK, NVARCHAR2, NLS_COMP 가 BINARY 가 아닌 소스는 1청크 (대형이면 WARN -> SPLIT_COLS 지정)
      DB 정렬이 C 가 아니면 verify/repair 전에 임시 인덱스 pgmig_tx_<번호> 를 만듦 (디스크 여유 필요, cleanup 이 지움)
      sync 때 신규 행은 해당 청크를 통째로 다시 옮겨서 반영 (숫자/날짜처럼 새 청크로 분리하지 않음)
    - repair 는 FK/트리거를 끈 상태(session_replication_role=replica)로 지웠다 다시 넣음
      -> 끝나고 관련 FK 의 고아 행을 자동 검사해서 있으면 WARN + 이슈 기록 (차단은 안 함)


5. Oracle 지원 범위
---------------------------------------------------------------------
[자동]
  스키마        소문자로 생성. SCHEMA_MAP 으로 이름 변경
  테이블/데이터 아래 타입 매핑. NOT NULL
  PK / UK       DEFERRABLE 유지
  FK            ON DELETE CASCADE / SET NULL, DEFERRABLE 유지, 스키마 간 FK 포함
  CHECK         식 변환 후 생성 시도 (실패 -> 가이드)
  NOVALIDATE    CHECK/FK 는 NOT VALID 로 생성 + WARN
  인덱스        일반/복합/UNIQUE/DESC. 비트맵/리버스 -> btree. 함수기반은 식 변환 후 시도
                TO_CHAR(날짜) 인덱스는 <스키마>.ora_to_char() 를 만들어 사용 (이관 후에도 남음)
  default       리터럴, SYSDATE, SYSTIMESTAMP, NVL, EMPTY_CLOB, seq.NEXTVAL 등 변환 후 시도
  시퀀스        현재 값(last_number)부터, CYCLE/CACHE/감소 시퀀스 포함
  identity      ALWAYS / BY DEFAULT, 소스 다음 값부터 (NUMBER -> bigint)
  코멘트        테이블/컬럼
  파티션        RANGE / LIST / HASH / 복합(RANGE-LIST 등 2단계), 다중 컬럼 RANGE, MAXVALUE,
                LIST 의 NULL / DEFAULT 파티션, INTERVAL(현재 있는 파티션까지)
  뷰            아래 "SQL 변환" 적용 후 생성 시도. 의존 순서는 반복 시도로 자동 해결
  SQL 변환      (뷰 / CHECK / 함수기반 인덱스 / default)
                (+) -> LEFT JOIN, ROWNUM -> LIMIT / row_number(), MINUS, DUAL, WITH READ ONLY
                CONNECT BY -> WITH RECURSIVE (LEVEL, PRIOR, NOCYCLE, CONNECT_BY_ROOT/ISLEAF, SYS_CONNECT_BY_PATH,
                  ORDER SIBLINGS BY, DUAL CONNECT BY LEVEL <= n). 데이터가 순환하면 오라클은 ORA-01436, PostgreSQL 은 끝나지 않음
                  -> 순환할 수 있는 데이터면 temp_file_limit / statement_timeout 을 걸어둘 것
                PIVOT / UNPIVOT (서브쿼리에 컬럼이 나열된 경우), MONTHS_BETWEEN
                NVL, NVL2, DECODE(NULL=NULL 포함), GREATEST/LEAST(NULL 규칙), SYSDATE, SYS_GUID, BITAND
                TRUNC(날짜[,형식]), ADD_MONTHS/LAST_DAY(월말 규칙), 날짜 +- 숫자, 날짜 - 날짜, TO_DATE, DATE 리터럴, CAST
                LISTAGG, SUBSTR(음수 위치), INSTR, REPLACE, LENGTHB, LPAD/RPAD, TO_CHAR/TO_NUMBER 1인자
                || 와 빈 문자열의 NULL 처리, 정수 나눗셈(1/2 = 0.5)
                결과가 달라질 수 있으면 바꾸지 않고 실패시킴 (예: 컬럼 타입을 모르는 TRUNC, ORDER BY 와 같은 블록의 ROWNUM, 'RR' 형식)

[시도 후 실패하면 수동 (리포트 7번 + r_manual/ 에 원인/가이드/고칠 SQL)]
  뷰            MODEL, 조인과 섞인 CONNECT BY, 테이블에 바로 쓴 PIVOT, OR 로 묶인 (+), PL/SQL 함수 호출 등
  CHECK/인덱스/default 식에 오라클 전용 함수 (SUBSTRB ...)
  파티션 테이블의 PK/UK 에 파티션 키가 없는 경우 (오라클 글로벌 인덱스)
  제약 이름이 다른 테이블 이름과 같은 경우
  NOVALIDATE 였던 UNIQUE 에 중복 데이터

[PL/SQL: 변환은 안 하고 원본만 뽑음 (리포트 8번, r_manual/plsql/, r_manual/plsql_summary.txt)]
  프로시저/함수/패키지/트리거/타입의 원본을 객체당 파일 하나로 저장
  파일 머리에 난이도(쉬움/보통/어려움)와 손볼 기능별 대체 방법을 적음. 난이도는 기능과 줄 수로 매긴 대략값
  암호화(WRAPPED)된 객체와 권한이 없어 안 보이는 객체는 따로 표시. 문자열로 만든 동적 SQL 안은 못 봄
  PL/SQL 이 많으면 ora2pg 를 같이 쓰는 게 나음

[이관 안 함 -> 목록만 (리포트 MANUAL, r_manual/plsql_objects.txt)]
  시노님/MVIEW/DB Link/Job, GTT, 비활성(DISABLED) 제약,
  가상 컬럼의 식(값은 이관), REFERENCE/SYSTEM 파티션과 다중 컬럼 LIST 파티션(일반 테이블로),
  INTERVAL 파티션의 앞으로 생길 파티션, 유저/롤/권한

[이관 제외 (리포트 ERROR)]
  미지원 타입 컬럼이 있는 테이블 (사용자 정의 타입, SDO_GEOMETRY, ROWID, JSON, BOOLEAN ...)
  대소문자 접으면 이름이 같아지는 테이블/컬럼

타입 매핑
  VARCHAR2/NVARCHAR2(n)        varchar(n)      (n = 문자 수 기준)
  CHAR/NCHAR(n)                char(n)
  CLOB/NCLOB/LONG              text
  BLOB/RAW/LONG RAW/BFILE      bytea
  NUMBER(p,0)  p<5/p<10/p<19   smallint / integer / bigint
  NUMBER(p,0)  p>=19           numeric(p)
  NUMBER(p,s)                  numeric(p,s)
  NUMBER / 음수 scale / s>p    numeric
  FLOAT                        numeric
  BINARY_FLOAT / BINARY_DOUBLE real / double precision
  DATE                         timestamp(0)
  TIMESTAMP(n)                 timestamp(min(n,6))   7자리부터 반올림. 23:59:59.9999995 이상은 다음 날이 됨
                               (9999-12-31 23:59:59.999999999 -> 10000-01-01)
  TIMESTAMP WITH [LOCAL] TZ    timestamptz
  INTERVAL ...                 interval
  XMLTYPE                      xml

이름: 대문자 이름은 소문자로, 대소문자 혼용("MixedCase")은 그대로. 63byte 넘으면 잘림(WARN).
오라클의 '' 는 NULL 이므로 그대로 NULL 로 들어옴.
시퀀스 값은 analyze 시점 기준 -> 소스 서비스 중지 후 analyze 할 것


6. 다른 도구와 비교
---------------------------------------------------------------------
[실측 1] ora2pg 25.0 과 Oracle 19.3 -> PostgreSQL 18.7 (서로 다른 서버, 14테이블 3,167만 행, 병렬 4, 각 1회)
  상세/조건/안 재본 것: bench/RESULT_oracle19c.txt   재현: bench/ORACLE_BENCH_GUIDE.txt

                         pgmig                      ora2pg (기본 방식)
  데이터 적재            53초                       약 447초 (테이블별 시간 합)
  제약 + 인덱스          19초                       21초
  전 행 값 검증          51초                       안 재봄
  NUMBER(12,2)           numeric(12,2)              double precision (PG_NUMERIC_TYPE 기본값)
  NUMBER(19) 최대값      그대로                     bigint 범위 초과로 중단 (MODIFY_TYPE 필요)
  기원전 날짜            그대로                     서기로 바뀜
  빈 LOB (길이 0)        그대로                     NULL
  뷰 7개 / 인덱스 6개    6 / 6 (SQL 변환 추가 후)   4 / 6
  PL/SQL, 트리거         원본만 추출                변환해 줌 <- ora2pg 가 나음
  * ora2pg 의 oracle_fdw 방식과 테이블 동시 처리(-P)는 안 재봄 (더 빨라질 수 있음)
  * 뷰는 "만들어졌는지" 를 셈. pgmig 는 처음엔 1 / 5 였고, SQL 변환을 추가한 뒤 같은 뷰로 다시 잰 값 (행 수만 1/15).
    그 6개는 viewcheck 로 오라클 뷰와 전 행 일치 확인. ora2pg 뷰의 결과 값은 비교 안 함
  * 변환만 따로 비교 (오라클 없이, 테스트 뷰 39개를 PG16 에 생성): pgmig 35 / ora2pg 32. 상세 bench/RESULT_oracle19c.txt

[실측 2] pgloader 3.6.7 과 PostgreSQL -> PostgreSQL (같은 서버, PG16, JOBS/workers=4)
  데이터: orders 100만 / skew 30만(PK 치우침) / events 25만(복합 PK) / textpk 25만(문자 PK)
  재현: bash bench/compare_pgloader.sh   (결과: bench/result.txt)

                         pgmig                      pgloader
  이관 시간              5.36초 (install~index)     8.28초
  검증                   3.23초 (건수 + 전 컬럼 해시)  없음
  원본 대비 행 해시      4개 테이블 일치             4개 테이블 일치
  타입 보존              varchar(50) 유지            varchar(50) -> text (기본 캐스팅 규칙)
  타깃 변조 3건 후       verify 가 불일치 청크 3개 지목, 없음 (변조 그대로)
                         repair 3.36초로 그 청크만 복구 -> 원본과 일치
                                                     복구하려면 전체 재적재
  기타                   -                           1회 COPY 도중 멈춤 관찰 (재시도 시 정상)
  * 같은 서버 안의 FDW 라 pgmig 에 유리한 조건. 실제 Oracle -> PG 는 실측 1 참고

[기능 비교 - 문서 기준, 직접 돌려보지 않음]
  ora2pg              사실상 표준. PL/SQL 변환, 이관 비용 산정 리포트, 데이터 비교 테스트 (속도/정확도는 위 실측 1)
  ora_migrator        (CYBERTEC) pgmig 와 같은 구조 (oracle_fdw + PG 안의 staging). 증분(incremental) 이관 지원
                      -> pgmig 는 CDC 없음. 대신 매일 시간 나눠 이관 + sync(범위 밖 신규 행 추가, verify+청크 재이관)로
                         컷오버 다운타임을 "마지막 sync 시간" 으로 줄임 (행 단위 증분은 아님)
  AWS SCT + DMS       CDC 포함, 클라우드 전제
  pgmig 강점          청크 단위 검증 -> diff(PK 지목) -> repair -> cleanup 게이트 로 이어지는 정합성 루프,
                      bash + psql 만 (폐쇄망), 끝나면 툴 흔적 제거


7. 테스트 상태 (솔직하게)
---------------------------------------------------------------------
실제 Oracle 19c 로 검증한 것 (2026-12-31, Oracle 19.3 EE AL32UTF8 -> PG 18.7, oracle_fdw 2.9.0)
  상세: bench/RESULT_oracle19c.txt   재현: test/oracle/ROUNDS.txt
  - 딕셔너리 조회     파티션/FK/identity/시퀀스/뷰 등 전체 쿼리 (ORA_DICT=dba)
  - 값 변환           오라클이 직접 계산한 값과 컬럼별 비교. TIMESTAMP(9) 반올림과 0x00 제거 외 차이 없음
                      (한글/이모지/조합 문자, NUMBER(38)/1E-130, NaN/Inf, 기원전 날짜, 시간대, 5MB BLOB, 150만 자 CLOB, LONG, XMLTYPE)
  - 객체 변환         check_result.sql 106개 항목 PASS (파티션 9종, 제약, identity, 뷰, 의도한 실패 포함)
  - 대용량            3,167만 행 적재 53초 + 인덱스 19초 + 전 행 검증 51초 (JOBS=4)
  - 분할 push down    숫자 PK 범위는 INDEX RANGE SCAN. DATE 분할은 TO_DATE 조건으로 인덱스 사용 가능
  - SCN 고정 읽기     계좌 이체가 도는 중 이관: ORA_USE_SCN=on 합계 일치 / off 는 8,059.17 어긋남
  - 정합성 루프       소스 변경 5건, 타깃 손상 5건을 verify 가 모두 찾고 repair 로 복구
  - 나눠 이관 + sync  마감 멈춤 -> 이어서 -> 소스의 신규/수정/삭제 반영 -> 230개 지표 전부 일치
  - 파티션 없는 날짜  청크 실패, 기존 데이터 유지, 파티션 추가 후 이어서 완료
  - fdw/ 스크립트     Rocky 9 + PG 18.7 에서 Instant Client 23.26.4 받기 -> 빌드 -> 19c 접속, 쓰는 DB 가 있으면 제거 거부
  - PL/SQL 원본 추출  2회차 객체 8개 모두 추출, 난이도가 예상값과 같음
  - 문자 PK 분할      대소문자/기호/한글/앞 공백이 섞인 10만 행 -> 2만 행씩 5청크, 전 행 일치, 빠지거나 겹친 행 없음
  - 뷰 변환 + 비교    2회차 데이터: 7개 중 6개 생성(PL/SQL 함수 1개 제외), 6개 모두 일치 (가장 큰 뷰 100만 행)
                      3회차 데이터: 뷰 12개 모두 생성, viewcheck 로 12개 모두 오라클 뷰와 전 행 일치
                      1회차 데이터: 20개 중 17개 생성, 16개 일치 (v_dual 은 SYSDATE 라 1초 차이)
                      (확인된 변환: (+) 조인, CONNECT BY PRIOR + LEVEL, PIVOT, DECODE, ROWNUM, LISTAGG, NVL, NVL2, ADD_MONTHS,
                       TRUNC(날짜), MINUS, ||, 스키마/한글 이름)

무료 Oracle XE 로 자동 실행한 것 (Actions 의 oracle-xe, 수동 실행. 상세: bench/RESULT_oracle_xe.txt)
  - 11g AL32UTF8 / 11g KO16MSWIN949 / 21c KO16MSWIN949 에서 1회차와 2회차(SCALE=1) 이관 -> 채점 불일치 0
    (TIMESTAMP(9) 반올림과 0x00 제거 외. 11g XE 에 없는 파티션 등은 빠짐)

오라클 없이 돌리는 자동 테스트 (PR 마다 PG 15 ~ 19 에서 전부 실행: .github/workflows/test.yml)
  - test/selftest.sh (postgres_fdw) 104개 항목 통과. 정렬이 바이트 순서와 다른 DB(ICU ko)에서도 한 번 더
      install ~ cleanup 전체 흐름, 병렬 청크 이관, count/full 검증, 누락·변조·초과 탐지,
      diff, repair, 중단된 청크 재시도, cleanup 게이트,
      PK 치우침 분위수 분할(최대 청크 29000 -> 10000행), 복합 PK 선두 컬럼 분할,
      문자 PK 분할(대소문자/기호/한글/CHAR 공백), ASCII 경계를 못 만들면 WARN, repair 후 FK 고아 행 검출,
      마감 graceful stop (conf/옵션, 진행 중 청크 커밋, 평균 소요시간 기반 청크 건너뛰기, 다음 실행 이어가기),
      SPLIT_COLS (문자 PK 테이블을 시각 컬럼으로 / PK 없는 테이블을 중복·NULL 있는 숫자 컬럼으로),
      sync (PK·시각 범위 밖 신규 행 -> 새 청크, 기존 범위 UPDATE/DELETE -> verify+redo, 소스와 전 컬럼 해시 일치)
  - test/convert/run_convert.sh : SQL 변환 112개. 변환한 문장을 실행해 오라클 규칙대로의 값과 비교 (C 로케일 DB 포함)
  - test/lint_oracle_queries.py : 오라클로 보내는 쿼리의 컬럼 이름 겹침/별칭 누락 검사 (오라클 없이)
  - test/mock_oracle/run_mock.sh : test/oracle 데이터와 같은 모양의 가짜 오라클 딕셔너리로
      타입 매핑, 파티션 DDL 과 실제 행 라우팅, 뷰 변환/의존 재시도, default/시퀀스/identity,
      실패 DDL 가이드, 수동 작업 폴더, resolved / 수동 생성 뷰 감지,
      분할 컬럼 오라클 범위 조건 생성 (DATE -> TO_DATE, TIMESTAMP, 문자, NULL 포함 첫 청크), PL/SQL 원본 추출과 난이도
  - test/fdw/run_fdw.sh : fdw/ 스크립트 21개 항목 (가짜 Instant Client 로 받기 -> 빌드 -> PG 에 로드 -> 제거)

아직 확인 못 한 것
  - PostgreSQL 19 로 실제 오라클 이관 (오라클 없이 되는 테스트 전부와 oracle_fdw 2.9.0 의 PG 쪽 컴파일은 19.0 에서 통과)
  - Instant Client 19 (fdw/download.sh --client 19) 로 구버전 오라클 접속
  - NOCYCLE, SYS_CONNECT_BY_PATH, CONNECT_BY_ROOT/ISLEAF, UNPIVOT, MONTHS_BETWEEN 의 실제 오라클 비교 (지금은 test/convert 의 계산값으로만 확인)
  - 11g 의 파티션 테이블 (11g XE 에 파티션 기능이 없음)
  - 12c / 18c / 23ai, SE2, RAC, KO16MSWIN949 외의 문자셋, ORA_DICT=all (최소 권한)
  - 이관 중 undo 부족(ORA-01555) 때 동작, 수백 GB 이상, HA 구성에 직접 이관
  - 1회차에서 REF_CODE 청크가 첫 시도에 한 번 실패하고 재시도에 성공한 원인
    (그때는 ORA 번호가 저장되지 않았음. 지금은 청크 에러에 같이 남음)


8. 소스 DB 추가하는 법 (DB2, MSSQL, MySQL ... 지금은 오라클만 지원)
---------------------------------------------------------------------
sql/src_<type>.sql 에 아래 4개만 구현하면 core 는 그대로 씀.
  PROCEDURE pgmig.src_<type>_catalog()                   pgmig.tables/columns/constraints/indexes/sequences/
                                                         partitions/comments/views/issues 채우기
  FUNCTION  pgmig.src_<type>_stage_sql(table_id) text    CREATE FOREIGN TABLE pgmig_stage.t<id> ... 문 반환
  FUNCTION  pgmig.src_<type>_stats(table_id, col, from, kind)    (lo, hi, cnt) 반환. from 이 있으면 col >= from 범위만
  FUNCTION  pgmig.src_<type>_count(table_id, col, lo, hi, kind)  bigint 반환
    kind: NULL(숫자 PK) / num / time(lo/hi 는 epoch 초) / text(lo/hi 는 pgmig.tbounds 의 id). 범위는 pgmig.cond(col, lo, hi, kind) 와 같아야 함
  (선택) FUNCTION pgmig.src_<type>_bounds(table_id, col, n, kind)  numeric[] 분위수 경계 (없으면 균등 분할)
         FUNCTION pgmig.src_<type>_tbounds(table_id, col, n)       text[] 문자 PK 분위수 경계 (없으면 1청크)
         FUNCTION pgmig.src_<type>_chunk_sql(tasks)                청크 전용 foreign table (FDW 가 조건을 소스로 못 보낼 때)
         FUNCTION pgmig.src_<type>_view_sql(view_id)               소스 뷰를 읽는 foreign table (없으면 viewcheck 안 됨)
그리고 pgmig.sh 의 cmd_install 에 CREATE SERVER 옵션 한 줄 추가.


9. 라이선스
---------------------------------------------------------------------
MIT License — Copyright (c) 2026 naturalTuna (https://github.com/naturalTuna/pgmig)
저작권 표기와 라이선스 문구(LICENSE)를 남기면 누구나 사용·수정·재배포할 수 있음.
코드 파일 상단의 SPDX-License-Identifier: MIT / Copyright 줄은 지우지 말 것.
