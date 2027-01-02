#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# =====================================================================
# 오라클 테스트 데이터 회차 관리 — 오라클 서버에서 oracle 계정으로 실행
#   bash round.sh status            지금 들어 있는 테스트 데이터 / 디스크 여유 (조회만)
#   bash round.sh load 1            1회차: 변환 기능   (작음)
#   bash round.sh load 2 [SCALE]    2회차: 정확도+속도 (기본 SCALE 1. 크기를 보고 키울 것)
#   bash round.sh load 3 [SCALE]    3회차: 운영 시나리오 (기본 SCALE 3)
#   bash round.sh change 1|2|3|4    3회차 전용: 이관하는 동안 소스가 바뀌는 상황
#   bash round.sh fp                지금 데이터로 정답지(bench_fp_oracle.csv) 다시 만들기
#   bash round.sh clean             테스트 데이터 전부 삭제
#
#   load 는 "기존 테스트 데이터 삭제 -> 적재 -> 개수 확인 -> 정답지 생성" 까지 한 번에 함
#   지우는 대상은 아래 TEST_USERS 계정과 테이블스페이스 PGMIG_TS 뿐. 다른 계정은 건드리지 않음
#   옵션(환경변수): ORA_CONN(기본 //localhost:1521/orclpdb1)  ORA_PW(system 비번, 없으면 물어봄)
#                   YES=1(확인 질문 생략)  KEEP_FREE_GB(디스크에 남겨둘 여유, 기본 6)
# =====================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-$HOME/pgmover_round}"
ORA_CONN="${ORA_CONN:-//localhost:1521/orclpdb1}"
KEEP_FREE_GB="${KEEP_FREE_GB:-6}"
TEST_USERS="'PGMIG_SRC','PGMIG_REF','PGMIG_EXT','PGMIG_BENCH','PGMIG_FP','PGMIG_HIST','PGMIG_OPS','PGMIG_READER'"
export NLS_LANG=AMERICAN_AMERICA.AL32UTF8

die() { echo "[실패] $*" >&2; exit 1; }
usage() { sed -n '6,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
command -v sqlplus >/dev/null || die "sqlplus 가 없음. oracle 계정인지 확인 (su - oracle)"

# 비밀번호는 명령행(ps)에 안 보이게 stdin 으로 전달
run_sql() { { printf 'CONNECT system/"%s"@%s\n' "$ORA_PW" "$ORA_CONN"; cat; } | sqlplus -S -L /nolog 2>&1; }
one() { printf 'SET HEADING OFF FEEDBACK OFF PAGESIZE 0 LINESIZE 400 TRIMSPOOL ON\n%s\n' "$1" | run_sql | sed '/^[[:space:]]*$/d; s/^[[:space:]]*//; s/[[:space:]]*$//'; }
num() { local v; v=$(one "$1"); [[ "$v" =~ ^-?[0-9]+$ ]] || die "조회 실패: $v"; echo "$v"; }

login() {
  if [[ -z "${ORA_PW:-}" ]]; then read -rsp "오라클 system 비밀번호: " ORA_PW; echo; fi
  [[ "$ORA_PW" != *'"'* && "$ORA_PW" != *$'\n'* ]] || die "비밀번호에 큰따옴표/개행은 사용할 수 없음"
  local r; r=$(one "SELECT 'CONN_OK' FROM DUAL;")
  [[ "$r" == "CONN_OK" ]] || die "접속 실패 ($ORA_CONN): $r"
  DATA_DIR=$(one "SELECT SUBSTR(MIN(file_name), 1, INSTR(MIN(file_name), '/', -1)) FROM dba_data_files WHERE tablespace_name = 'SYSTEM';")
  [[ "$DATA_DIR" == /* ]] || die "데이터파일 경로를 못 읽음: $DATA_DIR"
}
free_gb() { df -Pk "$DATA_DIR" 2>/dev/null | awk 'NR==2 {print int($4/1048576)}'; }

status() {
  echo "== 테스트 계정별 크기 (MB)"
  one "SELECT u.username || '  ' || NVL((SELECT ROUND(SUM(bytes)/1048576) FROM dba_segments s WHERE s.owner = u.username), 0)
         FROM dba_users u WHERE u.username IN ($TEST_USERS) ORDER BY 1;" | sed 's/^/  /'
  echo "== 전용 테이블스페이스"
  one "SELECT file_name || '  ' || ROUND(bytes/1048576) || 'MB / 최대 ' || ROUND(maxbytes/1048576) || 'MB' FROM dba_data_files WHERE tablespace_name = 'PGMIG_TS';" | sed 's/^/  /'
  echo "== undo / temp (데이터를 넣으면 같이 늘어남)"
  one "SELECT tablespace_name || '  ' || ROUND(SUM(bytes)/1048576) || 'MB' FROM (SELECT tablespace_name, bytes FROM dba_data_files WHERE tablespace_name LIKE 'UNDO%'
         UNION ALL SELECT tablespace_name, bytes FROM dba_temp_files) GROUP BY tablespace_name;" | sed 's/^/  /'
  echo "== 디스크 여유: $(free_gb)GB ($DATA_DIR)"
}

confirm() { [[ "${YES:-}" == 1 ]] && return 0; local a; read -rp "$1 [y/N]: " a; [[ "${a,,}" == y ]] || { echo "취소"; exit 1; }; }

clean() {
  local left n
  n=$(num "SELECT COUNT(*) FROM v\$session WHERE username IN ($TEST_USERS);")
  [[ "$n" == 0 ]] || die "테스트 계정으로 접속 중인 세션이 ${n}개 있음. pgmover 가 돌고 있으면 끝난 뒤 다시"
  run_sql <<SQL | sed '/^[[:space:]]*$/d; s/^/  /'
SET FEEDBACK OFF SERVEROUTPUT ON
BEGIN
  FOR u IN (SELECT username FROM dba_users WHERE username IN ($TEST_USERS)) LOOP
    EXECUTE IMMEDIATE 'DROP USER ' || u.username || ' CASCADE';
    DBMS_OUTPUT.PUT_LINE('삭제: ' || u.username);
  END LOOP;
  FOR t IN (SELECT 1 FROM dba_tablespaces WHERE tablespace_name = 'PGMIG_TS') LOOP
    EXECUTE IMMEDIATE 'DROP TABLESPACE PGMIG_TS INCLUDING CONTENTS AND DATAFILES CASCADE CONSTRAINTS';
    DBMS_OUTPUT.PUT_LINE('삭제: 테이블스페이스 PGMIG_TS');
  END LOOP;
END;
/
SQL
  left=$(num "SELECT (SELECT COUNT(*) FROM dba_users WHERE username IN ($TEST_USERS)) + (SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = 'PGMIG_TS') FROM DUAL;")
  [[ "$left" == 0 ]] || die "아직 ${left}개가 남아 있음 (위 메시지 확인)"
  echo "  테스트 데이터 없음. 디스크 여유 $(free_gb)GB"
}

# 오래 걸리는 작업을 돌리면서 진행 상황 출력. show_progress <pid> <한 줄을 만드는 함수>
show_progress() {
  local pid="$1" fn="$2" line last='' t=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 2; t=$((t + 2))
    line=$("$fn")
    if [[ -n "$line" && ( "$line" != "$last" || $((t % 30)) == 0 ) ]]; then
      echo "  [$((t / 60))분 $((t % 60))초] $line"; last="$line"
    fi
  done
  wait "$pid"
}
load_line() {   # 몇 번째 단계인지 + 지금까지 들어간 크기
  local cur total mb
  total=$(grep -cE '^PROMPT ==' "$WORK/load.sql")
  cur=$(grep -cE '^== ' "$WORK/load.log")
  [[ $cur -gt 0 ]] || return 0
  mb=$(stat -c %s "${DATA_DIR}pgmig_ts01.dbf" 2>/dev/null || echo 0)
  echo "적재 단계 $cur/$total ($(grep -E '^== ' "$WORK/load.log" | tail -1 | sed 's/^== //')), 데이터 $((mb / 1048576))MB"
}
fp_line() {
  local n; n=$(one "SELECT COUNT(DISTINCT owner || '.' || tab) FROM PGMIG_FP.FP WHERE metric IN ('rows', 'error');")
  [[ "$n" =~ ^[0-9]+$ ]] || return 0
  echo "정답지 $n/$FP_WANT 테이블 ($((n * 100 / (FP_WANT > 0 ? FP_WANT : 1)))%)"
}

round_owners() {   # 지금 들어 있는 회차 -> 지문 대상 스키마
  local r; r=$(one "SELECT MIN(username) FROM dba_users WHERE username IN ('PGMIG_SRC','PGMIG_BENCH','PGMIG_OPS');")
  case "$r" in
    PGMIG_SRC)   echo "'PGMIG_SRC','PGMIG_REF'" ;;
    PGMIG_BENCH) echo "'PGMIG_BENCH'" ;;
    PGMIG_OPS)   echo "'PGMIG_OPS','PGMIG_HIST'" ;;
    *) die "테스트 데이터가 없음. 먼저 load" ;;
  esac
}

run_file() {   # run_file <sql 파일> <로그> [인자]  (WORK 에서 실행)
  ( cd "$WORK" && printf '@%s %s\n' "$1" "${3:-}" | run_sql ) > "$2"
}

fingerprint() {
  local own; own=$(round_owners) || exit 1
  sed "s/^DEFINE FP_OWNERS = .*/DEFINE FP_OWNERS = \"$own\"/" "$HERE/06_bench_fingerprint.sql" > "$WORK/fp.sql"
  rm -f "$WORK/bench_fp_oracle.csv"
  echo "== 정답지 계산 (오라클 안에서 직접)"
  FP_WANT=$(num "SELECT COUNT(*) FROM dba_tables WHERE owner IN ($own) AND temporary = 'N' AND nested = 'NO' AND (iot_type IS NULL OR iot_type = 'IOT') AND secondary = 'N' AND table_name NOT LIKE 'BIN\$%';")
  : > "$WORK/fp.log"
  run_file fp.sql "$WORK/fp.log" &
  show_progress $! fp_line
  grep -E '실패|ORA-|SP2-' "$WORK/fp.log" | sed 's/^/  /'
  [[ -s "$WORK/bench_fp_oracle.csv" ]] || die "정답지가 안 만들어짐. $WORK/fp.log 확인"
  sed -i '/^[[:space:]]*$/d' "$WORK/bench_fp_oracle.csv"
  # 표 하나라도 빠진 정답지로 채점하면 안 되므로 여기서 멈춤
  local want="$FP_WANT" got
  got=$(num "SELECT COUNT(*) FROM PGMIG_FP.FP WHERE metric = 'rows';")
  if [[ "$want" != "$got" ]] || grep -qE '실패:|ORA-[0-9]+|SP2-[0-9]+' "$WORK/fp.log"; then
    echo "  [FAIL] 정답지 테이블: $got (기대 $want)"
    die "정답지가 불완전함. 데이터는 들어가 있으니 고친 뒤 'bash round.sh fp' 만 다시. 로그: $WORK/fp.log"
  fi
  echo "  [PASS] 정답지 테이블: $got"
  echo "  $WORK/bench_fp_oracle.csv ($(($(wc -l < "$WORK/bench_fp_oracle.csv") - 1))줄)"
}

load() {
  local n="$1" scale="${2:-}" file owners tabs views free max t0 bad=0
  case "$n" in
    1) file=01_oracle_testdata.sql; owners="'PGMIG_SRC','PGMIG_REF'"; tabs=45; views=20; scale= ;;
    2) file=05_bench_data.sql;      owners="'PGMIG_BENCH'"; tabs=14; views=7; scale="${scale:-1}" ;;
    3) file=07_ops_data.sql;        owners="'PGMIG_OPS','PGMIG_HIST'"; tabs=13; views=12; scale="${scale:-3}" ;;
    *) usage ;;
  esac
  [[ -z "$scale" || "$scale" =~ ^[1-9][0-9]?$ ]] || die "SCALE 은 1~99 정수"
  [[ -f "$HERE/$file" ]] || die "$HERE/$file 이 없음"
  confirm "기존 테스트 데이터를 전부 지우고 ${n}회차${scale:+ (SCALE=$scale)} 를 넣을까요?"
  echo "== 기존 테스트 데이터 삭제"; clean
  free=$(free_gb); max=$((free - KEEP_FREE_GB)); [[ $max -gt 30 ]] && max=30
  [[ $max -ge 2 ]] || die "디스크 여유 ${free}GB — 최소 $((KEEP_FREE_GB + 2))GB 필요"
  echo "== 테이블스페이스 PGMIG_TS (최대 ${max}GB — 넘으면 디스크가 차기 전에 에러로 멈춤)"
  one "CREATE TABLESPACE PGMIG_TS DATAFILE '${DATA_DIR}pgmig_ts01.dbf' SIZE 200M AUTOEXTEND ON NEXT 100M MAXSIZE ${max}G;" | sed 's/^/  /'
  [[ $(num "SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = 'PGMIG_TS';") == 1 ]] || die "테이블스페이스 생성 실패"
  sed "s/^DEFINE SCALE = .*/DEFINE SCALE = ${scale:-1}/" "$HERE/$file" > "$WORK/load.sql"
  echo "== ${n}회차 적재 중 ($file${scale:+, SCALE=$scale})"
  t0=$SECONDS
  : > "$WORK/load.log"
  run_file load.sql "$WORK/load.log" &
  show_progress $! load_line
  echo "  $((SECONDS - t0))초 걸림"

  echo "== 확인"
  local e inv ct cv skip strict st
  # 12.2 이상 + 파티션 옵션이면 빠지는 케이스가 없어야 함. 11g / 파티션 없는 에디션이면 SKIP 된 만큼 테이블 수를 빼고 확인
  strict=$(num "SELECT CASE WHEN (SELECT value FROM v\$option WHERE parameter = 'Partitioning') = 'TRUE'
                             AND (SELECT MAX(TO_NUMBER(REGEXP_SUBSTR(version, '^[0-9]+\.[0-9]+'), '999.99', 'NLS_NUMERIC_CHARACTERS=''.,''')) FROM v\$instance) >= 12.2 THEN 1 ELSE 0 END FROM DUAL;")
  skip=$(grep -cE '^ *SKIP ' "$WORK/load.log")
  e=$(grep -vE '^ *SKIP ' "$WORK/load.log" | grep -cE 'ORA-[0-9]+|SP2-[0-9]+')
  ct=$(num "SELECT COUNT(*) FROM dba_tables WHERE owner IN ($owners);")
  cv=$(num "SELECT COUNT(*) FROM dba_views WHERE owner IN ($owners);")
  inv=$(num "SELECT COUNT(*) FROM dba_objects WHERE owner IN ($owners) AND status <> 'VALID';")
  chk() { if [[ "$2" == "$3" ]]; then echo "  [PASS] $1: $2"; else echo "  [FAIL] $1: $2 (기대 $3)"; bad=1; fi; }
  if [[ "$strict" == 1 ]]; then
    chk "SKIP 줄" "$skip" 0
  else
    # 테이블 생성이 SKIP 된 개수 (데이터 적재 / 인덱스 / 일반 테이블로 대체한 것은 제외)
    st=$(grep -E '^ *SKIP ' "$WORK/load.log" | grep -vcE '^ *SKIP +([^:]* data|bitmap index [^:]*|BENCH_[^:]*|IX_[^:]*) :')
    tabs=$((tabs - st))
    echo "  [참고] 이 버전/에디션에 없는 기능으로 SKIP: ${skip}줄 (테이블 ${st}개 제외)"
    grep -E '^ *SKIP ' "$WORK/load.log" | cut -c1-110 | sed 's/^/    /'
  fi
  chk "에러 줄" "$e" 0; chk "테이블" "$ct" "$tabs"; chk "뷰" "$cv" "$views"; chk "INVALID 객체" "$inv" 0
  [[ "$e" == 0 && ( "$strict" == 0 || "$skip" == 0 ) ]] || grep -nE 'ORA-[0-9]+|SP2-[0-9]+|^ *SKIP ' "$WORK/load.log" | head -40 | sed 's/^/    /'
  status
  [[ $bad == 0 ]] || { echo; die "${n}회차 적재에 문제가 있음. 위 [FAIL] 과 $WORK/load.log 를 확인 (pgmover 이관은 아직 하지 말 것)"; }
  fingerprint
  echo; echo "[완료] ${n}회차 준비 끝. PG 서버에서 이관을 시작하면 됨 (정답지는 PG 서버로 복사)"
}

[[ $# -ge 1 ]] || usage
case "$1" in status|clean|fp|load|change) ;; *) usage ;; esac
mkdir -p "$WORK" || die "$WORK 생성 실패"
case "$1" in
  status) login; status ;;
  clean)  login; status; confirm "위 테스트 데이터를 전부 지울까요?"; clean ;;
  fp)     login; fingerprint ;;
  load)   [[ "${2:-}" =~ ^[123]$ ]] || usage; login; load "$2" "${3:-}" ;;
  change) [[ "${2:-}" =~ ^[1234]$ ]] || usage; login
          [[ $(num "SELECT COUNT(*) FROM dba_users WHERE username = 'PGMIG_OPS';") == 1 ]] || die "change 는 3회차 데이터에서만 가능 (load 3 먼저)"
          cp "$HERE/08_ops_changes.sql" "$WORK/change.sql"
          run_file change.sql "$WORK/change$2.log" "$2"; sed '/^[[:space:]]*$/d; s/^/  /' "$WORK/change$2.log"
          ! grep -qE 'ORA-[0-9]+|SP2-[0-9]+' "$WORK/change$2.log" || die "변경 중 에러 (전부 롤백됨)" ;;
esac
