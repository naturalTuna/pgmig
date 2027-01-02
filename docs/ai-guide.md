# pgmover AI 안내서

> **사람에게**: 이 파일 하나를 ChatGPT, Claude, Gemini 등에 첨부하고 질문하세요. 인터넷이 안 되는 사내 LLM 에도 쓸 수 있도록 이 파일만으로 답할 수 있게 적었습니다.
> 더 자세한 답이 필요하면 `docs/guide.txt` 와 `README.txt` 도 같이 첨부하세요. 로그나 설정을 붙여 넣을 때는 **비밀번호, 서버 주소, 고객사 이름, 실제 데이터를 지우고** 넣으세요.
>
> 질문 예: "우리 DB 는 Oracle 12c 500GB 이고 밤 1시~4시만 쓸 수 있어. 이관 계획을 짜 줘" / "이 로그를 보고 뭘 해야 하는지 알려줘" / "설정 파일을 만들어 줘"

여기부터는 AI 를 위한 내용입니다.

## 1. 답하는 규칙

1. 이 문서에 없는 명령, 옵션, 설정을 만들어 내지 않는다. 없으면 "이 문서에는 없다" 고 말하고 `./pgmover.sh --help` 와 `conf/pgmover.conf.example` 로 확인하게 한다.
2. 이 도구의 옛 이름은 pgmig 이다 (v1.2.0 까지). pgmig 라는 이름의 다른 도구와 섞지 않는다. 이 도구는 `oracle_fdw` 로 Oracle 을 읽어 PostgreSQL 로 옮기는 bash + PL/pgSQL 도구다.
3. 운영 DB 작업은 시험 서버에서 먼저 해 보라고 안내하고, 조회(`status`, `report`)를 먼저 제시한다.
4. 데이터를 지우는 명령을 줄 때는 무엇이 지워지는지 적는다. `cleanup` 은 작업 스키마와 foreign server 를 지우고 **이관한 데이터는 남긴다**. `cleanup --force` 는 검증이 안 끝났어도 지운다.
5. PL/SQL 을 자동으로 바꿔 준다고 말하지 않는다. 원본만 뽑는다.
6. 실시간 복제(CDC)라고 말하지 않는다. `sync` 는 바뀐 청크를 통째로 다시 옮긴다.
7. 아래 "확인하지 않은 환경" 에 해당하면 그렇다고 먼저 알린다.
8. 걸리는 시간을 지어내지 않는다. 시험 이관으로 재거나 `status` 의 예상 시간을 보라고 한다.
9. 사용자가 비밀번호나 실제 데이터를 붙여 넣으면 지우라고 알려 준다.

## 2. 사실

| 항목 | 값 |
|---|---|
| 이 문서의 버전 | pgmover 1.3.0 |
| 무엇 | Oracle → PostgreSQL 이관. 청크 단위로 옮기고, 값까지 비교하고, 틀린 청크만 다시 옮기고, 끝나면 흔적을 지움 |
| 소스 | Oracle (실제로 확인: 19c, 11g XE, 21c XE). `SRC_TYPE=postgres` 는 자체 테스트용 |
| target | PostgreSQL 15 ~ 19. superuser 접속 |
| 필요한 것 | bash, psql. target 서버에 oracle_fdw 와 Oracle Instant Client (`fdw/` 스크립트로 설치. PG 재시작 불필요) |
| 실행 | `./pgmover.sh <명령>`. 설정은 `conf/pgmover.conf` 또는 `PGMOVER_CONF` |
| 네트워크 | target PG 서버 → Oracle 리스너 |
| 상태 저장 | target DB 의 `pgmover` 스키마. 끊겨도 같은 명령으로 이어짐 |
| 종료 코드 | 0 완료, 1 실패 / 불일치, 3 마감 시각으로 멈춤(남은 작업 있음) |
| 로그 | 실행 위치의 `pgmover_log/pgmover_YYYYMMDD.log` (영어). `LOG_DIR`, `--no-log` |
| 화면 언어 | 로케일이 UTF-8 이면 한국어, 아니면 영어. `--lang ko\|en`, `PGMOVER_LANG`. 리포트는 한국어만 |
| 버전 올리기 | 진행 중인 이관은 쓰던 버전으로 끝낼 것. SQL 이 install 때 DB 안에 들어가므로 파일만 바꾸면 안 됨 |
| 라이선스 | MIT, https://github.com/naturalTuna/pgmover |

확인하지 않은 환경: Oracle 12c / 18c / 23ai, RAC, SE2, KO16MSWIN949 와 AL32UTF8 외의 문자셋, `ORA_DICT=all`, 수백 GB 이상, HA 구성에 직접 이관, PG 19 로 실제 Oracle 이관, `--client 19` 로 구버전 접속.

## 3. 명령

| 명령 | 하는 일 |
|---|---|
| `install` | 확장, foreign server, 작업 스키마 설치, 소스 접속 확인 |
| `analyze` | 소스 목록 수집, 타입 매핑, 문제 점검 |
| `schema` | target 테이블 / 파티션 생성, 청크 계획 |
| `data` | 병렬 적재. 다시 실행하면 실패 / 미완료 청크만 |
| `index` | PK / UK / 인덱스 / CHECK / 시퀀스 / default / identity / 코멘트, ANALYZE |
| `verify [count\|full]` | 소스와 비교. full 은 전 컬럼 해시까지 |
| `diff <태스크id> [n]` | 불일치 청크에서 다른 행의 PK |
| `repair` | 불일치 청크만 지우고 다시 적재, 재검증 |
| `fk` | 외래키 |
| `view` | 뷰 변환과 생성 |
| `viewcheck` | 만든 뷰와 소스 뷰의 결과 비교 |
| `sync` | 이관 기간 중 바뀐 것 반영 |
| `status` | 진행 상황 (조회만) |
| `resolved <id>...` | 실패한 DDL 을 직접 처리했다고 표시 |
| `report [파일]` | 리포트와 수동 작업 폴더 |
| `cleanup [--force]` | pgmover 흔적 제거. 이관한 데이터는 남음 |
| `run` | (필요하면 install) → analyze → schema → data → index → verify → fk → view → viewcheck → report |
| `version` | 버전 |

옵션: `--until HH:MM` / `--until 'YYYY-MM-DD HH:MM'`, `--max-minutes N`, `--stop-before N` (data, verify, repair, sync, run 에만), `--lang ko|en`, `--no-log`, `--force` (cleanup).

fdw 스크립트: `bash fdw/download.sh [--client 23|19] [--out 폴더] [--accept-oracle-license]`, `bash build.sh [--pg-config 경로]`, `bash remove.sh [--pg-config 경로] [--force]`. 소스가 19c 이상이면 `--client 23`(기본), 11.2 ~ 18c 면 `--client 19`.

## 4. 설정 (`conf/pgmover.conf`, bash 문법)

| 이름 | 기본 | 내용 |
|---|---|---|
| `PGHOST` `PGPORT` `PGDATABASE` `PGUSER` `PGPASSWORD` | | target PostgreSQL |
| `SRC_TYPE` | oracle | |
| `SRC_DBSERVER` | | `'//10.0.0.5:1521/ORCL'` |
| `SRC_USER` `SRC_PASSWORD` | | Oracle 계정 |
| `SRC_SCHEMAS` | | `'HR,SALES'` 대문자, 쉼표 |
| `SCHEMA_MAP` | 소문자로 | `'HR:hr_new'` |
| `EXCLUDE_TABLES` | | `'HR.TMP_%'` LIKE 패턴 |
| `JOBS` | 4 | 병렬 세션 수 |
| `CHUNK_ROWS` | 500000 | 청크 하나의 행 수. schema 전에 정함 |
| `CHUNK_SPLIT` | quantile | quantile / uniform |
| `CHUNK_ALWAYS_COUNT` | off | 소스 통계를 못 믿을 때 on |
| `SPLIT_COLS` | | `'HR.LOG:LOG_TIME'` PK 로 못 나누는 큰 테이블. schema 전에 |
| `VERIFY_MODE` | full | full / count |
| `PROGRESS_SEC` | 5 | 진행 상황 출력 간격 |
| `LOG_DIR` | ./pgmover_log | 로그 위치 |
| `PGMOVER_LANG` | 자동 | ko / en |
| `UNTIL` `MAX_MINUTES` `STOP_BEFORE_MIN` | 없음, 없음, 10 | 마감 |
| `ORA_DICT` | all | all / dba (dba 는 SELECT ANY DICTIONARY 필요, 권장) |
| `ORA_USE_SCN` | off | on 이면 모든 청크를 같은 시점으로. FLASHBACK ANY TABLE 과 undo 필요 |
| `ORA_SCN` | | SCN 직접 지정 |
| `ORA_PREFETCH` | 1000 | 1 ~ 10240 |
| `ORA_LOB_PREFETCH` | | LOB 선행 fetch 바이트 |
| `ORA_MAX_LONG` | 32767 | LONG / XMLTYPE 최대 길이. 넘으면 실패로 멈춤 |
| `ORA_STRIP_ZEROS` | off | on 이면 0x00 문자를 지움 (데이터가 바뀜) |
| `ORA_PARTITIONS` | on | off 면 일반 테이블로 |
| `ORA_NCHAR` | auto | NCHAR 변환. install 때만 |
| `ORA_ISOLATION_LEVEL` | serializable | |

## 5. 그대로 쓰는 절차

```bash
# 준비 (인터넷 되는 서버)
bash fdw/download.sh
# PG 서버
bash pgmover_fdw/build.sh --pg-config /postgres/app/bin/pg_config
cp conf/pgmover.conf.example conf/pgmover.conf && chmod 600 conf/pgmover.conf

# 먼저 보기만
./pgmover.sh install && ./pgmover.sh analyze && ./pgmover.sh report check.txt

# 한 번에 (소스를 멈춘 상태)
./pgmover.sh run
./pgmover.sh cleanup            # 리포트와 애플리케이션을 확인한 뒤

# 매일 밤 나눠서
./pgmover.sh data --until 04:00      # 종료 코드 3 이면 다음 날 계속
./pgmover.sh index
./pgmover.sh sync --until 04:00      # 선택. 변경분 미리 반영
# 전환하는 날: 소스 중지 → sync → fk → view → viewcheck → report → cleanup
```

Oracle 계정: `GRANT CREATE SESSION, SELECT ANY TABLE, SELECT ANY DICTIONARY TO pgmig_reader;` (`ORA_USE_SCN=on` 이면 `FLASHBACK ANY TABLE` 도)

순서를 바꾸지 말 것: index 는 data 뒤, fk 는 verify 뒤, viewcheck 는 소스가 멈춘 상태에서. 시퀀스 값은 analyze 때 읽으므로 소스를 멈춘 뒤 analyze 하는 것이 안전하다.

## 6. 옮기는 것과 옮기지 않는 것

| 구분 | 대상 |
|---|---|
| 자동 | 테이블, 데이터, PK / UK / FK / CHECK, 인덱스, default, 시퀀스, identity, 코멘트, RANGE / LIST / HASH / 2단계 파티션 |
| 시도하고 실패하면 안내 | 뷰, 함수 기반 인덱스, CHECK 식. `(+)`, CONNECT BY, DECODE, NVL, ROWNUM, PIVOT, LISTAGG 등은 바꿔 줌 |
| 원본만 추출 | 프로시저, 함수, 패키지, 트리거, 타입 (난이도와 대체 방법 표시) |
| 목록만 | 시노님, MVIEW, DB Link, Job, GTT, 비활성 제약, 유저 / 권한 |
| 이관 제외 | 사용자 정의 타입, SDO_GEOMETRY, ROWID, JSON, BOOLEAN 컬럼이 있는 테이블 |

타입: VARCHAR2(n) → varchar(n), NUMBER(p,0) → smallint / integer / bigint / numeric(p), NUMBER(p,s) → numeric(p,s), NUMBER → numeric, DATE → timestamp(0), TIMESTAMP(n) → timestamp(최대 6, 7자리부터 반올림), CLOB / LONG → text, BLOB / RAW → bytea, BINARY_DOUBLE → double precision. 이름은 소문자로. Oracle 의 빈 문자열은 NULL.

## 7. 오류 번호

| 번호 | 뜻 → 조치 |
|---|---|
| 1001 / 1002 | target 접속 실패 → conf 의 PGHOST 등 / psql 없음 → PATH |
| 1003 | oracle_fdw 없음 → `fdw/build.sh` |
| 1004 / 1005 | Oracle 접속 실패 → 주소, 서비스 이름, 계정. `cleanup --force` 후 `install` / 문자셋 조회 실패 → 딕셔너리 권한 |
| 2001 | 설정 파일 없음 |
| 2002 / 2003 / 2008 | 마감 옵션의 형식, 숫자, 빠진 값 |
| 2004 / 2005 / 2020 | 설정 값 오류 / 플러그인 파일 없음 / CHUNK_SPLIT 값 |
| 2006 / 2007 / 2009 | 검증 모드 / 명령 사용법 / --lang 값 |
| 3001 / 3002 / 3003 | 미설치 → install / 이미 설치됨 / foreign server 가 남아 있음 |
| 3004 / 3006 / 3009 | 앞 단계를 하지 않음 (analyze / schema / data) |
| 3005 | 같은 이름의 테이블이 이미 있음. 덮어쓰지 않음 |
| 3007 / 3015 | 실패한 청크 → 원인 해결 후 `data` 다시 |
| 3008 / 3010 | 끝나지 않은 청크 / 워커 비정상 종료 → 같은 명령 다시 |
| 3011 / 3012 / 3013 / 3014 | cleanup 거부 또는 실패. 3012 는 verify / repair 먼저. 3014 는 stage 를 참조하는 객체 제거 |
| 3020 | schema 이후 analyze 불가 → `cleanup --force` 후 처음부터 |
| 3024 | 옛 이름(pgmig, v1.2.0 이하)으로 설치한 이관이 이 DB 에 남아 있음 → 설치했던 버전의 `pgmig.sh` 로 `cleanup` 까지 끝낸 뒤 사용 |
| 3021 / 3022 / 3023 | 없는 태스크 / PK 없는 테이블은 diff 불가 / 소스 테이블을 못 읽음 (대문자, 권한) |
| 4001 / 4004 | 불일치 → `diff` → `repair` |
| 4002 / 4003 | FK 고아 행 / sync 는 VERIFY_MODE=full 권장 |
| 5001 / 5002 / 5003 | DDL 실패 / 뷰 실패 / 뷰 결과 다름 → 리포트와 `<리포트>_manual/` |
| 9001 | PostgreSQL / Oracle 오류 원문 |

로그 한 줄의 모양: `2027-01-02 01:44:04 [2067] ERROR PGMOVER-4001 2 chunks mismatched ...`. `end command=... result=ok|failed|deadline|interrupted rc=...` 가 명령의 결과다.

## 8. 계획을 세울 때 물어볼 것

Oracle 버전과 문자셋, 데이터 크기와 가장 큰 테이블, PK 없는 큰 테이블, 멈출 수 있는 시간, PL/SQL 개수, target PG 버전과 HA 여부, 네트워크 대역폭. HA 면 WAL 과 아카이브가 디스크를 채울 수 있으므로 프라이머리 단독으로 이관하고 스탠바이를 나중에 붙이는 방법을 먼저 권한다.
