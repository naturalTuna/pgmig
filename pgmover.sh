#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# =====================================================================
# pgmover : FDW 기반 anyDB -> PostgreSQL 마이그레이션 (설치 -> 이관 -> 검증 -> 삭제)
#   소스: oracle (oracle_fdw), postgres (postgres_fdw, selftest 용)
#   필요한 것: bash, psql  (target 서버에 해당 FDW 가 설치되어 있어야 함)
# =====================================================================
set -euo pipefail
umask 077   # 리포트 / 수동작업 / 임시 파일은 실행 계정만 읽기 (스키마 구조·오류 메시지 포함)

VERSION=1.3.0
BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 옛 이름(pgmig, v1.2.0 까지)의 환경변수와 설정 파일도 받음. 둘 다 있으면 새 이름이 우선
PGMOVER_LANG=${PGMOVER_LANG:-${PGMIG_LANG:-}}
CONF="${PGMOVER_CONF:-${PGMIG_CONF:-$BASE/conf/pgmover.conf}}"
[ -f "$CONF" ] || [ -n "${PGMOVER_CONF:-${PGMIG_CONF:-}}" ] || [ ! -f "$BASE/conf/pgmig.conf" ] || CONF="$BASE/conf/pgmig.conf"
PROG="$(basename "$0")"

# ---------------------------------------------------------------------
# 화면 언어: --lang > PGMOVER_LANG > 로케일이 UTF-8 이면 ko, 아니면 en.  로그 파일은 항상 영어
# ---------------------------------------------------------------------
detect_lang() {
  case "${PGMOVER_LANG:-}" in ko|en) UI=$PGMOVER_LANG; return 0 ;; esac
  local l=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
  case "${l,,}" in *.utf-8*|*.utf8*) UI=ko ;; *) UI=en ;; esac
}
t() { if [ "$UI" = ko ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

# ---------------------------------------------------------------------
# 실행 로그: $LOG_DIR/pgmover_YYYYMMDD.log  (기본 ./pgmover_log. --no-log 로 끔)
#   형식: 날짜 시각 [pid] 등급 오류번호 내용(영어). 비밀번호와 데이터 값은 남기지 않음
#   번호: 1xxx 접속·설치 환경 / 2xxx 설정·옵션 / 3xxx 이관 / 4xxx 검증 / 5xxx DDL·뷰 / 9xxx SQL 오류 원문
# ---------------------------------------------------------------------
LOGF=""; NOLOG=no
open_log() {
  [ "$NOLOG" = no ] && [ -z "$LOGF" ] || return 0
  local d=${LOG_DIR:-pgmover_log} f
  f="$d/pgmover_$(date +%Y%m%d).log"
  if { mkdir -p "$d" && : >>"$f"; } 2>/dev/null; then LOGF=$(cd "$d" && pwd)/${f##*/}
  else echo "[pgmover] $(t "로그 파일을 만들 수 없어 기록하지 않음: $f (LOG_DIR 로 변경)" "cannot write the log file, logging is off: $f (change LOG_DIR)")" >&2; fi
}
to_log() {  # $1=등급  $2=내용
  [ -n "$LOGF" ] || return 0
  printf '%s [%s] %-5s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$$" "$1" "${2//$'\n'/ | }" >>"$LOGF" 2>/dev/null || true
}
# 오류 문구에 섞인 데이터 값을 가림 (따옴표로 끝나는 값, 접속 문자열의 비밀번호)
mask() { sed -E 's/(:[[:space:]]+)".*"[[:space:]]*$/\1"***"/; s/(password[[:space:]]*=[[:space:]]*)[^[:space:]]+/\1***/Ig'; }

say()  { echo "[pgmover $(date +%H:%M:%S)] $*"; }                                  # 화면에만
log()  { say "$(t "$1" "$2")"; to_log INFO "$2"; }
warn() { say "$(t "주의" WARN): $(t "$2" "$3") (PGMOVER-$1)"; to_log WARN "PGMOVER-$1 $3"; }
err()  { say "$(t "$2" "$3") (PGMOVER-$1)"; to_log ERROR "PGMOVER-$1 $3"; }
die()  { echo "[pgmover] ERROR: $(t "$2" "$3") (PGMOVER-$1)" >&2; to_log ERROR "PGMOVER-$1 $3"; exit 1; }

on_exit() {
  local rc=$? res
  trap - EXIT
  rm -rf "$TMPD"
  # 신호(Ctrl-C, kill)로 죽을 때도 $? 는 0 일 수 있음 -> 끝까지 갔을 때만 성공
  [ $rc -ne 0 ] || [ "$FINISHED" = yes ] || rc=130
  [ -n "$LOGF" ] || exit $rc
  case $rc in 0) res=ok ;; 3) res=deadline ;; 130) res=interrupted ;; *) res=failed ;; esac
  to_log INFO "end command=$cmd result=$res rc=$rc elapsed=${SECONDS}s"
  case $rc in 0|3) ;; *) echo "[pgmover] $(t "로그" log): $LOGF" >&2 ;; esac
  exit $rc
}

usage_ko() {
  cat <<EOF
사용법: $PROG <명령> [옵션]      (설정: \$PGMOVER_CONF 또는 conf/pgmover.conf)

  install            FDW 확장/서버/유저매핑 + pgmover 스키마 설치
  analyze            소스 카탈로그 수집, 타입 매핑, 이슈 점검
  schema             target 스키마/테이블 생성, stage foreign table 생성, 청크 계획
  data               데이터 이관 (병렬 JOBS). 실패/중단된 청크만 다시 돌림
  sync               이관 기간 중 소스 변경분 반영: 범위 밖 신규 행 -> 새 청크 적재, 전 청크 재검증, 불일치 재이관
  index              PK/UK/인덱스/CHECK/시퀀스/default/identity/코멘트 생성 + ANALYZE (실패분만 재시도)
  verify [count|full]  정합성 검증 (기본 VERIFY_MODE)
  diff <태스크id> [n]  불일치 청크에서 다른 행의 PK 를 n 개까지 출력
  repair             불일치 청크만 삭제 후 재이관하고 다시 검증
  fk                 FK 생성 (실패분만 재시도)
  view               뷰 변환 + 생성 시도 (실패분만 재시도. 의존 객체를 만든 뒤 다시 돌리면 됨)
  viewcheck          만든 뷰의 결과를 소스 뷰와 비교 (건수 + 전 행 해시. 소스가 바뀌지 않은 상태에서)
  status             진행 상황 요약
  resolved <id>...   실패한 DDL 을 수동으로 처리했다고 표시 (report 의 [id] 번호)
  report [파일]      전체 리포트 txt + 수동 작업 폴더(<파일>_manual/) 저장
  cleanup [--force]  pgmover 스키마/foreign table/서버/확장 제거 (검증 전부 OK 일 때만, --force 는 무시)
  run                install(미설치 시) -> analyze -> schema -> data -> index -> verify -> fk -> view -> viewcheck -> report
  version            버전 출력

권장 순서: install -> analyze -> (report 로 이슈 확인) -> schema -> data -> index -> verify -> fk -> view -> viewcheck -> report -> cleanup

마감 옵션 (data / verify / repair / sync / run) — 매일 정해진 시간만 이관할 때
  --until HH:MM[:SS] | 'YYYY-MM-DD HH:MM'   이 시각까지 (지난 시각이면 다음 날)     conf: UNTIL
  --max-minutes N                          지금부터 N 분까지                        conf: MAX_MINUTES
  --stop-before N                          마감 N 분 전부터 새 청크 시작 안 함 (기본 10)  conf: STOP_BEFORE_MIN
  진행 중인 청크는 끝까지 적재(커밋)하고 멈춤. 남은 청크는 다음 실행에서 이어서 진행
  종료 코드: 0 완료 / 1 실패·불일치 / 3 마감으로 멈춤(남은 작업 있음)

공통 옵션
  --lang ko|en   화면 언어 (기본: 로케일이 UTF-8 이면 ko, 아니면 en. PGMOVER_LANG 로도 지정). 리포트 본문은 한국어
  --no-log       실행 로그를 남기지 않음 (기본: ./pgmover_log/pgmover_YYYYMMDD.log 에 영어로 기록. 위치는 conf 의 LOG_DIR)
EOF
}
usage_en() {
  cat <<EOF
Usage: $PROG <command> [options]      (config: \$PGMOVER_CONF or conf/pgmover.conf)

  install            install the FDW extension, server, user mapping and the pgmover schema
  analyze            read the source catalog, map types, check issues
  schema             create target schemas / tables and stage foreign tables, plan chunks
  data               load data (JOBS in parallel). Only failed or unfinished chunks are loaded again
  sync               apply source changes: new rows -> new chunks, verify all chunks, reload mismatches
  index              create PK/UK/indexes/CHECK/sequences/defaults/identity/comments + ANALYZE (retries failed ones)
  verify [count|full]  verify data (default: VERIFY_MODE)
  diff <task id> [n]   show up to n primary keys of different rows in a mismatched chunk
  repair             delete and reload mismatched chunks, then verify them again
  fk                 create foreign keys (retries failed ones)
  view               convert and create views (retries failed ones)
  viewcheck          compare view results with the source (row count + hash of all rows)
  status             show progress
  resolved <id>...   mark a failed DDL as done manually ([id] in the report)
  report [file]      write the full report and a folder for manual work (<file>_manual/)
  cleanup [--force]  remove everything pgmover created (only when all chunks are verified, unless --force)
  run                install (if needed) -> analyze -> schema -> data -> index -> verify -> fk -> view -> viewcheck -> report
  version            print the version

Recommended order: install -> analyze -> (check the report) -> schema -> data -> index -> verify -> fk -> view -> viewcheck -> report -> cleanup

Deadline options (data / verify / repair / sync / run)
  --until HH:MM[:SS] | 'YYYY-MM-DD HH:MM'   stop at this time (next day if already past)      conf: UNTIL
  --max-minutes N                          stop N minutes from now                           conf: MAX_MINUTES
  --stop-before N                          no new chunk in the last N minutes (default 10)   conf: STOP_BEFORE_MIN
  Running chunks are finished and committed. The next run continues with the rest
  Exit code: 0 done / 1 failed or mismatched / 3 stopped by deadline

Common options
  --lang ko|en   screen language (default: ko if the locale is UTF-8, otherwise en. Also set by PGMOVER_LANG). Reports are in Korean
  --no-log       do not write the log (default: ./pgmover_log/pgmover_YYYYMMDD.log, in English. Change with LOG_DIR in the config)
EOF
}
usage() { if [ "$UI" = ko ]; then usage_ko; else usage_en; fi; }

# 공통 옵션은 어느 위치에 와도 됨
REST=(); OPT_LANG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --lang)   OPT_LANG=${2:-none}; shift; [ $# -eq 0 ] || shift ;;
    --lang=*) OPT_LANG=${1#*=}; shift ;;
    --no-log) NOLOG=yes; shift ;;
    *) REST+=("$1"); shift ;;
  esac
done
set -- ${REST[@]+"${REST[@]}"}
detect_lang
case "$OPT_LANG" in
  "") ;;
  ko|en) UI=$OPT_LANG ;;
  *) die 2009 "--lang 은 ko 또는 en" "--lang must be ko or en" ;;
esac

[ $# -ge 1 ] || { usage; exit 1; }
case "$1" in -h|--help|help) usage; exit 0 ;; -V|--version|version) echo "pgmover $VERSION"; exit 0 ;; esac

cmd=$1
case "$cmd" in
  install|analyze|schema|data|sync|index|verify|diff|repair|fk|view|viewcheck|status|resolved|report|cleanup|run) ;;
  *) usage; exit 1 ;;
esac
FINISHED=no
TMPD=$(mktemp -d)
trap on_exit EXIT

[ -f "$CONF" ] || open_log
[ -f "$CONF" ] || die 2001 "설정 파일 없음: $CONF  (conf/pgmover.conf.example 을 복사해서 작성)" "config file not found: $CONF  (copy conf/pgmover.conf.example)"
# shellcheck disable=SC1090
source "$CONF"
PGMOVER_LANG=${PGMOVER_LANG:-${PGMIG_LANG:-}}
[ -n "$OPT_LANG" ] || detect_lang     # conf 에 PGMOVER_LANG 을 적었을 수 있음
open_log

SRC_TYPE="${SRC_TYPE:-oracle}"
JOBS="${JOBS:-4}"
CHUNK_ROWS="${CHUNK_ROWS:-500000}"
VERIFY_MODE="${VERIFY_MODE:-full}"
PROGRESS_SEC="${PROGRESS_SEC:-5}"
for v in PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD; do
  if [ -n "${!v:-}" ]; then export "${v?}"; fi
done

# pgmover.lang: 타깃 DB 안의 함수가 오류 문구를 화면 언어로 내게 함 (pgmover.fail)
export PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning -c pgmover.lang=$UI"
PSQL=(psql -X -q -v ON_ERROR_STOP=1)
# psql 실행. 오류는 화면에 그대로 내고 로그에도 남김 (DETAIL / CONTEXT 는 데이터 값이 섞이므로 로그에서 뺌)
px() {
  local e rc=0
  e=$(mktemp "$TMPD/e.XXXXXX")
  "${PSQL[@]}" "$@" 2>"$e" || rc=$?
  # pgmover 가 낸 오류면 번호(DETAIL) 까지만. 그 뒤 CONTEXT 는 함수 호출문이라 볼 필요 없음
  [ ! -s "$e" ] || { sed '/PGMOVER-[0-9]\{4\} /q' "$e" >&2; sql_err_log "$e"; }
  rm -f "$e"
  return $rc
}
sql_err_log() {
  [ -n "$LOGF" ] || return 0
  local code
  # pgmover 가 낸 오류는 DETAIL 에 번호와 영어 문구가 있음
  code=$(grep -oE 'PGMOVER-[0-9]{4} .*' "$1" | head -1 || true)
  if [ -n "$code" ]; then to_log ERROR "$code"; return 0; fi
  { grep -E '(ERROR|FATAL|PANIC): |^psql: ' "$1" || head -1 "$1"; } | head -5 | mask \
    | while IFS= read -r line; do to_log ERROR "PGMOVER-9001 $line"; done
}
q()  { px -At -c "$1"; }      # 값만
qt() { px -c "$1"; }          # 표로
# 조회 결과를 줄마다 로그에만 (실패 목록 등)
q_log() {
  [ -n "$LOGF" ] || return 0
  px -At -c "$2" | mask | while IFS= read -r line; do to_log "$1" "  $line"; done
}
one_line() { echo "split_part(coalesce($1, ''), E'\\n', 1)"; }

check_target() {
  command -v psql >/dev/null || die 1002 "psql 이 없음. PostgreSQL 클라이언트를 설치하거나 PATH 에 추가" "psql not found. Install the PostgreSQL client or add it to PATH"
  q "SELECT 1" >/dev/null || die 1001 "target PostgreSQL 접속 실패 (위 오류와 conf 의 PGHOST / PGPORT / PGDATABASE / PGUSER 확인)" \
                                      "cannot connect to the target PostgreSQL (see the error above, check PGHOST / PGPORT / PGDATABASE / PGUSER in the config)"
}

installed()      { [ "$(q "SELECT count(*) FROM pg_namespace WHERE nspname = 'pgmover'")" = "1" ]; }
# 옛 이름으로 설치한 이관이 남아 있으면 그 버전으로 끝내야 함 (스키마 이름이 달라 이어서 할 수 없음)
check_old_name() {
  [ "$(q "SELECT count(*) FROM pg_namespace WHERE nspname = 'pgmig'")" = "0" ] \
    || die 3024 "옛 이름(pgmig)으로 설치한 이관이 이 DB 에 남아 있음. 설치했던 버전의 pgmig.sh 로 cleanup 까지 끝낸 뒤 사용할 것" \
                "a migration installed under the old name (pgmig) is still in this database. Finish it, including cleanup, with the pgmig.sh version that installed it"
}
need_installed() { installed || check_old_name; installed || die 3001 "pgmover 미설치. 먼저: $PROG install" "pgmover is not installed in the target database. Run first: $PROG install"; sync_conf; }

# conf 파일의 조정 가능한 값을 매 명령마다 DB(pgmover.config) 에 반영 -> conf 고치고 다시 실행하면 적용됨
#   (src_type/서버 접속정보는 install 때만. ORA_SCN 은 비어 있으면 자동으로 잡은 값을 유지)
CONF_KEYS=(schemas:SRC_SCHEMAS schema_map:SCHEMA_MAP exclude_tables:EXCLUDE_TABLES chunk_rows:CHUNK_ROWS
           chunk_split:CHUNK_SPLIT split_cols:SPLIT_COLS
           chunk_always_count:CHUNK_ALWAYS_COUNT ora_dict:ORA_DICT ora_use_scn:ORA_USE_SCN ora_prefetch:ORA_PREFETCH
           ora_lob_prefetch:ORA_LOB_PREFETCH ora_max_long:ORA_MAX_LONG ora_strip_zeros:ORA_STRIP_ZEROS
           ora_partitions:ORA_PARTITIONS)
sync_conf() {
  local kv k v args=() vals=""
  for kv in "${CONF_KEYS[@]}"; do
    k=${kv%%:*}; v=${kv#*:}
    args+=(-v "$k=${!v:-}")
    vals+="${vals:+,}('$k', :'$k')"
  done
  if [ -n "${ORA_SCN:-}" ]; then args+=(-v "ora_scn=$ORA_SCN"); vals+=",('ora_scn', :'ora_scn')"; fi
  echo "INSERT INTO pgmover.config (key, value) VALUES $vals ON CONFLICT (key) DO UPDATE SET value = excluded.value;" \
    | px "${args[@]}" -f - >/dev/null
}

# ---------------------------------------------------------------------
# 마감 시각 (graceful stop). DEADLINE/STOP 은 epoch 초, 없으면 빈 값
#   STOP = DEADLINE - STOP_BEFORE_MIN 분 : 이 시각 이후엔 새 청크를 시작하지 않음
# ---------------------------------------------------------------------
DEADLINE=""; STOP=""; DL_STOP=NULL; DL_END=NULL
set_deadline() {
  local now t
  now=$(date +%s)
  if [ -n "${UNTIL:-}" ]; then
    if [[ "$UNTIL" =~ ^[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?$ ]]; then
      t=$(date -d "today $UNTIL" +%s) || die 2002 "--until 시각 형식 오류: $UNTIL" "invalid time for --until: $UNTIL"
      [ "$t" -gt "$now" ] || t=$(date -d "tomorrow $UNTIL" +%s)
    else
      t=$(date -d "$UNTIL" +%s 2>/dev/null) || die 2002 "--until 형식: HH:MM[:SS] 또는 'YYYY-MM-DD HH:MM[:SS]' (입력: $UNTIL)" "--until format: HH:MM[:SS] or 'YYYY-MM-DD HH:MM[:SS]' (given: $UNTIL)"
    fi
    DEADLINE=$t
  fi
  if [ -n "${MAX_MINUTES:-}" ]; then
    [[ "$MAX_MINUTES" =~ ^[0-9]+$ ]] || die 2003 "MAX_MINUTES / --max-minutes 는 0 이상의 정수(분)" "MAX_MINUTES / --max-minutes must be an integer, 0 or greater (minutes)"
    t=$((now + MAX_MINUTES * 60))
    if [ -z "$DEADLINE" ] || [ "$t" -lt "$DEADLINE" ]; then DEADLINE=$t; fi
  fi
  [ -n "$DEADLINE" ] || return 0
  local m=${STOP_BEFORE_MIN:-10}
  [[ "$m" =~ ^[0-9]+$ ]] || die 2003 "STOP_BEFORE_MIN / --stop-before 는 0 이상의 정수(분)" "STOP_BEFORE_MIN / --stop-before must be an integer, 0 or greater (minutes)"
  STOP=$((DEADLINE - m * 60))
  DL_STOP="to_timestamp($STOP)"; DL_END="to_timestamp($DEADLINE)"
}
dl_msg() {  # $1=ko|en
  [ -n "$DEADLINE" ] || return 0
  local f=', deadline %s (new chunks start until %s)'
  [ "$1" = en ] || f=', 마감 %s (새 청크는 %s 까지만 시작)'
  # shellcheck disable=SC2059
  printf "$f" "$(date -d "@$DEADLINE" '+%m-%d %H:%M:%S')" "$(date -d "@$STOP" '+%H:%M:%S')"
}
time_up() { [ -n "$STOP" ] && [ "$(date +%s)" -ge "$STOP" ]; }

# 실패/중단된 청크를 다시 대기 상태로. 살아 있는 세션(다른 실행)이 잡고 있는 running 은 건드리지 않음
reset_stale() {
  q "UPDATE pgmover.tasks SET status = 'pending', pid = NULL
      WHERE status = 'failed'
         OR (status = 'running' AND (pid IS NULL OR pid NOT IN (SELECT pid FROM pg_stat_activity)))" >/dev/null
}

# 워커 N 개를 띄우고 끝날 때까지 진행 상황 출력.  $1=워커 SQL  $2=진행상황 SQL (값을 | 로)  $3,$4=출력 형식 ko, en
progress() {  # $1=SQL $2=형식
  local v; v=$(q "$1") || return 0
  IFS='|' read -r -a v <<<"$v"
  # shellcheck disable=SC2059
  printf "$2" "${v[@]}"
}
run_workers() {
  local sql=$1 prog=$2 pids=() i rc=0 tick=0
  for ((i = 0; i < JOBS; i++)); do
    px -c "SET synchronous_commit = off" -c "$sql" >/dev/null &
    pids+=($!)
  done
  while kill -0 "${pids[@]}" 2>/dev/null; do
    sleep 1
    tick=$((tick + 1))
    if [ $((tick % PROGRESS_SEC)) -eq 0 ]; then say "$(progress "$prog" "$(t "$3" "$4")")"; fi
  done
  for i in "${pids[@]}"; do wait "$i" || rc=1; done
  log "$(progress "$prog" "$3")" "$(progress "$prog" "$4")"     # 로그에는 끝났을 때만
  [ $rc -eq 0 ] || warn 3010 "비정상 종료한 워커 세션이 있음 (같은 명령을 다시 실행하면 이어서 진행)" "a worker session ended abnormally (run the same command again to continue)"
  return 0
}

# ---------------------------------------------------------------------
cmd_install() {
  check_old_name
  installed && die 3002 "이미 설치되어 있음 (처음부터 다시 하려면 cleanup --force)" "already installed (to start over: cleanup --force)"
  local ext srv map
  case "$SRC_TYPE" in
    oracle)
      ext=oracle_fdw
      [ -n "${SRC_DBSERVER:-}" ] || die 2004 "SRC_DBSERVER 필요 (예: //10.0.0.5:1521/ORCL)" "SRC_DBSERVER is required (example: //10.0.0.5:1521/ORCL)"
      srv="CREATE SERVER pgmover_src FOREIGN DATA WRAPPER oracle_fdw OPTIONS (dbserver :'dbserver', isolation_level :'iso');"
      ;;
    postgres)
      ext=postgres_fdw
      srv="CREATE SERVER pgmover_src FOREIGN DATA WRAPPER postgres_fdw OPTIONS (host :'shost', port :'sport', dbname :'sdb');"
      ;;
    *) die 2004 "지원하지 않는 SRC_TYPE: $SRC_TYPE (oracle / postgres)" "unsupported SRC_TYPE: $SRC_TYPE (oracle / postgres)" ;;
  esac
  [ -f "$BASE/sql/src_${SRC_TYPE}.sql" ] || die 2005 "플러그인 파일 없음: sql/src_${SRC_TYPE}.sql" "plugin file not found: sql/src_${SRC_TYPE}.sql"
  [ -n "${SRC_SCHEMAS:-}" ] || die 2004 "SRC_SCHEMAS 필요" "SRC_SCHEMAS is required"
  [ "$(q "SELECT count(*) FROM pg_available_extensions WHERE name = '$ext'")" = "1" ] \
    || die 1003 "target 서버에 $ext 가 설치되어 있지 않음 (바이너리 먼저 설치. oracle_fdw 는 fdw/download.sh -> build.sh)" "$ext is not installed on the target server (install the binaries first. oracle_fdw: fdw/download.sh -> build.sh)"
  [ "$(q "SELECT count(*) FROM pg_foreign_server WHERE srvname = 'pgmover_src'")" = "0" ] \
    || die 3003 "foreign server pgmover_src 가 이미 있음" "foreign server pgmover_src already exists"

  if [ -n "${SRC_PASSWORD:-}" ]; then
    map="CREATE USER MAPPING FOR CURRENT_USER SERVER pgmover_src OPTIONS (user :'suser', password :'spass');"
  else
    map="CREATE USER MAPPING FOR CURRENT_USER SERVER pgmover_src OPTIONS (user :'suser');"
  fi
  local ext_created=no
  [ "$(q "SELECT count(*) FROM pg_extension WHERE extname = '$ext'")" = "0" ] && ext_created=yes

  log "설치: $ext / server pgmover_src / schema pgmover, pgmover_stage" "install: $ext / server pgmover_src / schema pgmover, pgmover_stage"
  {
    echo '\getenv spass PGMOVER_SPASS'
    echo "CREATE EXTENSION IF NOT EXISTS $ext;"
    echo "$srv"
    echo "$map"
    cat "$BASE/sql/core.sql" "$BASE/sql/src_${SRC_TYPE}.sql"
    cat <<'EOF'
INSERT INTO pgmover.config (key, value) VALUES
  ('src_type', :'src_type'), ('ext', :'ext'), ('ext_created', :'ext_created'),
  ('schemas', :'schemas'), ('schema_map', :'schema_map'), ('exclude_tables', :'exclude_tables'),
  ('chunk_rows', :'chunk_rows'), ('chunk_always_count', :'chunk_always_count'),
  ('ora_dict', :'ora_dict'), ('ora_use_scn', :'ora_use_scn'), ('ora_scn', :'ora_scn'),
  ('ora_prefetch', :'ora_prefetch'), ('ora_lob_prefetch', :'ora_lob_prefetch'),
  ('ora_max_long', :'ora_max_long'), ('ora_strip_zeros', :'ora_strip_zeros'),
  ('ora_partitions', :'ora_partitions');
EOF
  } | PGMOVER_SPASS="${SRC_PASSWORD:-}" px -1 \
        -v dbserver="${SRC_DBSERVER:-}" -v iso="${ORA_ISOLATION_LEVEL:-serializable}" \
        -v shost="${SRC_PG_HOST:-localhost}" -v sport="${SRC_PG_PORT:-5432}" -v sdb="${SRC_PG_DBNAME:-postgres}" \
        -v suser="${SRC_USER:-}" \
        -v src_type="$SRC_TYPE" -v ext="$ext" -v ext_created="$ext_created" \
        -v schemas="$SRC_SCHEMAS" -v schema_map="${SCHEMA_MAP:-}" -v exclude_tables="${EXCLUDE_TABLES:-}" \
        -v chunk_rows="$CHUNK_ROWS" -v chunk_always_count="${CHUNK_ALWAYS_COUNT:-off}" \
        -v ora_dict="${ORA_DICT:-all}" -v ora_use_scn="${ORA_USE_SCN:-off}" -v ora_scn="${ORA_SCN:-}" \
        -v ora_prefetch="${ORA_PREFETCH:-1000}" -v ora_lob_prefetch="${ORA_LOB_PREFETCH:-}" \
        -v ora_max_long="${ORA_MAX_LONG:-32767}" -v ora_strip_zeros="${ORA_STRIP_ZEROS:-off}" \
        -v ora_partitions="${ORA_PARTITIONS:-on}" \
        -f - >/dev/null

  if [ "$SRC_TYPE" = oracle ]; then
    log "소스 접속 테스트" "testing source connection"
    q "SELECT oracle_diag('pgmover_src')" || die 1004 "오라클 접속 실패. 접속 정보 수정 후 cleanup --force -> install 다시" "cannot connect to Oracle. Fix the connection settings, then cleanup --force -> install"
    # NCHAR / NVARCHAR2 는 DB 문자셋과 별개(유니코드). oracle_fdw 는 기본으로 DB 문자셋을 거쳐 읽으므로
    # 소스가 KO16MSWIN949 같은 문자셋이면 거기 없는 글자가 에러 없이 바뀜 (verify 도 같은 값으로 읽어서 못 잡음) -> nchar 옵션
    local cs nchar=${ORA_NCHAR:-auto}
    cs=$(q "SELECT pgmover.ora_charset()") || die 1005 "소스 문자셋 조회 실패" "failed to read the source character set"
    case "$nchar" in
      auto) if [ "$cs" = AL32UTF8 ]; then nchar=off; else nchar=on; fi ;;
      on|off) ;;
      *) die 2004 "ORA_NCHAR 는 auto / on / off" "ORA_NCHAR must be auto / on / off" ;;
    esac
    [ "$nchar" = off ] || q "ALTER SERVER pgmover_src OPTIONS (ADD nchar 'true')"
    log "소스 문자셋: $cs (NCHAR/NVARCHAR2 별도 변환: $nchar)" "source character set: $cs (separate NCHAR/NVARCHAR2 conversion: $nchar)"
  fi
  log "설치 완료" "install finished"
}

cmd_analyze() {
  need_installed
  log "소스 카탈로그 수집 중" "reading the source catalog"
  q "CALL pgmover.analyze()"
  qt "SELECT count(*) FILTER (WHERE migrate) AS \"$(t "이관 대상 테이블" "tables to migrate")\", count(*) FILTER (WHERE NOT migrate) AS \"$(t "제외" "excluded")\" FROM pgmover.tables"
  qt "SELECT level, count(*) AS cnt FROM pgmover.issues GROUP BY level ORDER BY level"
  log "상세 내용은: $PROG report" "details: $PROG report"
}

cmd_schema() {
  need_installed
  [ "$(q "SELECT count(*) FROM pgmover.tables WHERE migrate")" != "0" ] || die 3004 "이관 대상 테이블 없음 (analyze 먼저)" "no table to migrate (run analyze first)"
  q "CALL pgmover.gen_ddl()"
  q "UPDATE pgmover.ddl SET status = 'pending', error = NULL WHERE phase = 'pre' AND status IN ('failed', 'running')"
  q "CALL pgmover.run_ddl('pre')"
  if [ "$(q "SELECT count(*) FROM pgmover.ddl WHERE phase = 'pre' AND status = 'failed'")" != "0" ]; then
    qt "SELECT object, error FROM pgmover.ddl WHERE phase = 'pre' AND status = 'failed' ORDER BY id"
    q_log ERROR "SELECT format('%s: [%s] %s', object, sqlstate, $(one_line error)) FROM pgmover.ddl WHERE phase = 'pre' AND status = 'failed' ORDER BY id LIMIT 30"
    die 3005 "테이블 생성 실패 (target 에 같은 이름의 테이블이 이미 있으면 덮어쓰지 않음)" "failed to create tables (existing tables with the same name are not overwritten)"
  fi
  log "stage foreign table 생성" "creating stage foreign tables"
  q "CALL pgmover.make_stage()"
  log "청크 계획 수립 (큰 테이블은 소스에서 min/max/count 조회)" "planning chunks (min/max/count are read from the source for large tables)"
  q "CALL pgmover.plan_tasks()"
  qt "SELECT count(DISTINCT table_id) AS tables, count(*) AS chunks FROM pgmover.tasks"
}

PROG_DATA="SELECT concat_ws('|', count(*) FILTER (WHERE status = 'done'), count(*), count(*) FILTER (WHERE status = 'failed'), coalesce(sum(rows) FILTER (WHERE status = 'done'), 0)) FROM pgmover.tasks"

cmd_data() {
  need_installed
  [ "$(q "SELECT count(*) FROM pgmover.tasks")" != "0" ] || die 3006 "청크 없음 (schema 먼저)" "no chunks (run schema first)"
  if time_up; then log "이미 마감 시각$(dl_msg ko) -> 시작하지 않음" "deadline already reached$(dl_msg en) -> not started"; return 3; fi
  reset_stale
  # 남은 청크의 stage 테이블은 현재 설정(ORA_STRIP_ZEROS, ORA_MAX_LONG 등)으로 다시 만듦
  q "CALL pgmover.make_stage(true)"
  log "데이터 이관 시작 (JOBS=$JOBS$(dl_msg ko))" "data migration started (JOBS=$JOBS$(dl_msg en))"
  load_chunks
}

# 대기 청크 적재 + 결과 판정 (0 완료 / 1 실패 / 3 마감으로 남음)
load_chunks() {
  run_workers "CALL pgmover.worker($DL_STOP, $DL_END)" "$PROG_DATA" "청크 %s/%s 완료, 실패 %s, 적재 %s rows" "chunks %s/%s done, %s failed, %s rows loaded"
  if [ "$(q "SELECT count(*) FROM pgmover.tasks WHERE status = 'failed'")" != "0" ]; then
    qt "SELECT k.id AS task, pgmover.rel(k.table_id) AS tbl, pgmover.cond(k.pk_col, k.lo, k.hi, k.split_kind) AS chunk, k.status, k.error FROM pgmover.tasks k WHERE k.status = 'failed' ORDER BY k.id LIMIT 30"
    q_log ERROR "SELECT format('task %s %s: %s', k.id, pgmover.rel(k.table_id), $(one_line k.error)) FROM pgmover.tasks k WHERE k.status = 'failed' ORDER BY k.id LIMIT 30"
    err 3007 "실패한 청크가 있음. 원인 해결 후 data 를 다시 실행하면 실패분만 재시도" "some chunks failed. Fix the cause and run data again to retry only the failed ones"
    return 1
  fi
  local left
  left=$(q "SELECT count(*) FROM pgmover.tasks WHERE status <> 'done'")
  if [ "$left" != "0" ] && [ -n "$DEADLINE" ]; then
    log "마감으로 멈춤: 남은 청크 ${left}개 (진행 중이던 청크는 커밋 완료). 다음 실행에서 이어서 진행" "stopped by deadline: $left chunks left (running chunks were committed). The next run continues"
    qt "SELECT pgmover.rel(table_id) AS tbl, count(*) AS \"$(t "남은 청크" "chunks left")\" FROM pgmover.tasks WHERE status <> 'done' GROUP BY table_id ORDER BY table_id"
    return 3
  fi
  if [ "$left" != "0" ]; then
    qt "SELECT k.id AS task, pgmover.rel(k.table_id) AS tbl, pgmover.cond(k.pk_col, k.lo, k.hi, k.split_kind) AS chunk, k.status FROM pgmover.tasks k WHERE k.status <> 'done' ORDER BY k.id LIMIT 30"
    err 3008 "끝나지 않은 청크 ${left}개 (다른 실행이 진행 중이거나 워커가 비정상 종료). 다시 실행하면 이어서 진행" "$left chunks not finished (another run is active or a worker died). Run again to continue"
    return 1
  fi
  log "데이터 이관 완료" "data migration finished"
}

run_ddl_phase() {  # $1=phase  $2,$3=설명 ko, en
  need_installed
  q "UPDATE pgmover.ddl SET status = 'pending', error = NULL WHERE phase = '$1' AND status IN ('failed', 'running')"
  log "$2 (JOBS=$JOBS)" "$3 (JOBS=$JOBS)"
  run_workers "CALL pgmover.run_ddl('$1')" \
    "SELECT concat_ws('|', count(*) FILTER (WHERE status = 'done'), count(*), count(*) FILTER (WHERE status = 'failed')) FROM pgmover.ddl WHERE phase = '$1'" "DDL %s/%s 완료, 실패 %s" "DDL %s/%s done, %s failed"
  if [ "$(q "SELECT count(*) FROM pgmover.ddl WHERE phase = '$1' AND status = 'failed'")" != "0" ]; then
    # 병렬 실행 중 락 충돌(deadlock 등)일 수 있으니 실패분만 직렬로 한 번 더
    q "UPDATE pgmover.ddl SET status = 'pending', error = NULL WHERE phase = '$1' AND status = 'failed'"
    q "CALL pgmover.run_ddl('$1')"
  fi
  if [ "$(q "SELECT count(*) FROM pgmover.ddl WHERE phase = '$1' AND status = 'failed'")" != "0" ]; then
    qt "SELECT id, object, '[' || sqlstate || '] ' || error AS error FROM pgmover.ddl WHERE phase = '$1' AND status = 'failed' ORDER BY id"
    q_log WARN "SELECT format('ddl #%s %s: [%s] %s', id, object, sqlstate, $(one_line error)) FROM pgmover.ddl WHERE phase = '$1' AND status = 'failed' ORDER BY id LIMIT 30"
    warn 5001 "실패한 DDL 은 수동 처리 대상 -> report 의 '수동 작업 가이드' 와 <리포트>_manual/ddl_failed.sql 참고" "failed DDL needs manual work -> see the manual guide in the report and <report>_manual/ddl_failed.sql"
  fi
}

# 문자 PK 로 나눈 테이블의 target 범위 조회용 임시 인덱스 (이미 있으면 그대로. cleanup 이 지움)
text_index() {
  [ "$(q "SELECT count(*) FROM pgmover.tasks WHERE split_kind = 'text' AND pgmover.split_ref(pk_col, 'text') LIKE '%COLLATE%'
                 AND to_regclass(format('%I.%I', (SELECT tgt_schema FROM pgmover.tables t WHERE t.id = table_id), 'pgmover_tx_' || table_id)) IS NULL")" = 0 ] && return 0
  log "문자 PK 분할 테이블에 임시 인덱스 생성 (pgmover_tx_*)" "creating temporary indexes for tables split by text keys (pgmover_tx_*)"
  q "CALL pgmover.text_index()"
}

do_verify() {  # $1=mode ; v_status='pending' 인 청크만 검증.  0 OK / 1 불일치·미검증 / 3 마감으로 남음
  text_index
  run_workers "CALL pgmover.verify_worker('$1', $DL_STOP)" \
    "SELECT concat_ws('|', count(*) FILTER (WHERE v_status IN ('ok', 'mismatch', 'error')), count(*), count(*) FILTER (WHERE v_status = 'ok'), count(*) FILTER (WHERE v_status = 'mismatch'), count(*) FILTER (WHERE v_status = 'error')) FROM pgmover.tasks WHERE status = 'done'" "검증 %s/%s, OK %s, 불일치 %s, 에러 %s" "verified %s/%s, OK %s, mismatch %s, error %s"
  q "UPDATE pgmover.tasks SET v_status = 'pending', pid = NULL
      WHERE v_status = 'running' AND (pid IS NULL OR pid NOT IN (SELECT pid FROM pg_stat_activity))" >/dev/null
  local bad left
  left=$(q "SELECT count(*) FROM pgmover.tasks WHERE status = 'done' AND v_status = 'pending'")
  if [ "$left" != "0" ] && [ -n "$DEADLINE" ]; then
    log "마감으로 검증 멈춤: 미검증 청크 ${left}개 (다음 실행에서 검증한 지 오래된 것부터 이어서)" "verification stopped by deadline: $left chunks not verified (the next run continues, oldest first)"
    return 3
  fi
  bad=$(q "SELECT count(*) FROM pgmover.tasks WHERE status <> 'done' OR v_status IS DISTINCT FROM 'ok'")
  if [ "$bad" != "0" ]; then
    qt "SELECT k.id AS task, pgmover.rel(k.table_id) AS tbl, pgmover.cond(k.pk_col, k.lo, k.hi, k.split_kind) AS chunk, k.status, coalesce(k.v_status, '-') AS verify, k.src_cnt, k.tgt_cnt, k.v_error FROM pgmover.tasks k WHERE k.status <> 'done' OR k.v_status IS DISTINCT FROM 'ok' ORDER BY k.id LIMIT 30"
    q_log ERROR "SELECT format('task %s %s: load=%s verify=%s source=%s target=%s %s', k.id, pgmover.rel(k.table_id), k.status, coalesce(k.v_status, '-'), k.src_cnt, k.tgt_cnt, $(one_line k.v_error)) FROM pgmover.tasks k WHERE k.status <> 'done' OR k.v_status IS DISTINCT FROM 'ok' ORDER BY k.id LIMIT 30"
    err 4001 "정합성 불일치/미검증 청크 ${bad}개.  행 확인: diff <task>   재이관: repair" "$bad chunks mismatched or not verified.  show rows: diff <task>   reload: repair"
    return 1
  fi
  log "정합성 검증 OK (mode=$1, 전 청크 일치)" "verification OK (mode=$1, all chunks match)"
}

cmd_verify() {
  need_installed
  local mode=${1:-$VERIFY_MODE}
  case "$mode" in count|full) ;; *) die 2006 "검증 모드는 count 또는 full" "verify mode must be count or full" ;; esac
  [ "$(q "SELECT count(*) FROM pgmover.tasks WHERE status = 'done'")" != "0" ] || die 3009 "이관 완료된 청크 없음" "no loaded chunk to verify"
  if time_up; then log "이미 마감 시각$(dl_msg ko) -> 시작하지 않음" "deadline already reached$(dl_msg en) -> not started"; return 3; fi
  q "UPDATE pgmover.tasks SET v_status = 'pending' WHERE status = 'done'" >/dev/null
  log "정합성 검증 시작 (mode=$mode, JOBS=$JOBS$(dl_msg ko))" "verification started (mode=$mode, JOBS=$JOBS$(dl_msg en))"
  do_verify "$mode"
}

cmd_diff() {
  need_installed
  [ $# -ge 1 ] || die 2007 "사용법: diff <태스크id> [개수]" "usage: diff <task id> [count]"
  [[ "$1" =~ ^[0-9]+$ && "${2:-20}" =~ ^[0-9]+$ ]] || die 2007 "태스크id/개수는 숫자" "task id and count must be numbers"
  qt "SELECT * FROM pgmover.diff($1, ${2:-20})"
}

cmd_repair() {
  need_installed
  local n ids rc=0
  if time_up; then log "이미 마감 시각$(dl_msg ko) -> 시작하지 않음" "deadline already reached$(dl_msg en) -> not started"; return 3; fi
  q "UPDATE pgmover.tasks SET status = 'pending', redo = true WHERE status = 'done' AND v_status = 'mismatch'" >/dev/null
  # 이전 실행에서 마감으로 못 끝낸 재이관 청크도 같이
  ids=$(q "SELECT coalesce(string_agg(DISTINCT table_id::text, ','), '') FROM pgmover.tasks WHERE redo AND status <> 'done'")
  n=$(q "SELECT count(*) FROM pgmover.tasks WHERE redo AND status <> 'done'")
  if [ "$n" = "0" ]; then log "불일치 청크 없음" "no mismatched chunk"; return 0; fi
  log "불일치 청크 ${n}개 재이관 (해당 범위 삭제 후 다시 적재$(dl_msg ko))" "reloading $n mismatched chunks (delete the range, then load again$(dl_msg en))"
  reset_stale
  q "CALL pgmover.make_stage(true)"
  text_index
  load_chunks || rc=$?
  [ $rc -eq 1 ] && return 1
  q "UPDATE pgmover.tasks SET v_status = 'pending' WHERE status = 'done' AND v_status IS NULL" >/dev/null
  # repair 는 FK/트리거를 끄고(session_replication_role=replica) 지웠다 넣으므로 고아 행 검사
  local orph
  orph=$(q "SELECT coalesce(string_agg(format('%s: %s -> %s 고아 %s행', fk, child, parent, orphans), E'\n'), '')
              FROM pgmover.fk_orphans('{${ids}}'::int[]) WHERE orphans > 0")
  if [ -n "$orph" ]; then
    warn 4002 "FK 고아 행 발견 (재이관 중 소스에서 부모 행이 바뀐 경우 등) — 확인 필요:" "orphan rows found for foreign keys (parent rows may have changed in the source during the reload) - check:"
    printf '%s\n' "$orph" | sed 's/^/    /'
    printf '%s\n' "$orph" | while IFS= read -r line; do
      q "INSERT INTO pgmover.issues (level, object, msg) VALUES ('WARN', 'repair', $(printf "%s" "$line" | sed "s/'/''/g; s/^/'/; s/$/'/"))" >/dev/null
    done
  elif [ -n "$ids" ]; then
    log "FK 고아 행 없음 (재이관 테이블 관련 FK 검사)" "no orphan rows (foreign keys of reloaded tables checked)"
  fi
  [ $rc -eq 3 ] && return 3
  log "재이관한 청크 재검증 (mode=$VERIFY_MODE)" "verifying reloaded chunks (mode=$VERIFY_MODE)"
  do_verify "$VERIFY_MODE"
}

# 이관 기간(며칠~몇 주) 중 소스가 계속 바뀌는 경우의 따라잡기.  0 전부 일치 / 1 실패·불일치 남음 / 3 마감
#   1) 분할 컬럼 범위 밖 신규 행: 적재가 끝난 마지막 청크를 닫고 그 뒤를 새 청크로 (catchup)
#   2) 대기 청크 적재 (신규 청크 + 전날 마감으로 못 한 청크)
#   3) 전 청크 재검증 (검증한 지 오래된 것부터 -> 시간 제한으로 며칠에 나눠 돌려도 한 바퀴 돎)
#   4) 불일치 청크(기존 범위 안의 UPDATE/DELETE) 만 삭제 후 재이관 -> 재검증
#   소스를 멈춘 뒤(컷오버) 마감 없이 한 번 더 돌리면 최종 정합성 확정
cmd_sync() {
  need_installed
  [ "$(q "SELECT count(*) FROM pgmover.tasks")" != "0" ] || die 3006 "청크 없음 (schema 먼저)" "no chunks (run schema first)"
  if time_up; then log "이미 마감 시각$(dl_msg ko) -> 시작하지 않음" "deadline already reached$(dl_msg en) -> not started"; return 3; fi
  local rc=0
  log "sync: 이관 기간 중 소스 변경분 반영 (JOBS=$JOBS$(dl_msg ko))" "sync: applying source changes (JOBS=$JOBS$(dl_msg en))"
  [ "$VERIFY_MODE" = full ] || warn 4003 "VERIFY_MODE=$VERIFY_MODE 는 건수만 비교 -> 값만 바뀐(UPDATE) 행은 못 잡음. sync 는 full 권장" "VERIFY_MODE=$VERIFY_MODE compares row counts only -> updated rows are not detected. full is recommended for sync"
  if [ "$(q "SELECT pgmover.cfg('ora_use_scn', 'off')")" = on ] && [ -z "${ORA_SCN:-}" ]; then
    q "DELETE FROM pgmover.config WHERE key = 'ora_scn'" >/dev/null
    log "ORA_USE_SCN=on: 새 SCN 시점으로 다시 읽음 (이전 SCN 은 undo 보존 기간이 지났을 수 있음)" "ORA_USE_SCN=on: reading at a new SCN (undo for the previous SCN may have expired)"
  fi
  q "CALL pgmover.make_stage(false)"

  log "[1/4] 분할 컬럼 범위 밖 신규 행 -> 새 청크" "[1/4] new rows outside the split range -> new chunks"
  local out
  out=$(px -c "SELECT * FROM pgmover.catchup()")
  printf '%s\n' "$out"
  reset_stale

  log "[2/4] 대기 청크 적재" "[2/4] loading pending chunks"
  load_chunks || rc=$?
  [ $rc -eq 0 ] || return $rc

  log "[3/4] 전 청크 재검증 (mode=$VERIFY_MODE, 검증한 지 오래된 것부터)" "[3/4] verifying all chunks (mode=$VERIFY_MODE, oldest first)"
  q "UPDATE pgmover.tasks SET v_status = 'pending' WHERE status = 'done' AND v_status IS DISTINCT FROM 'mismatch'" >/dev/null
  do_verify "$VERIFY_MODE" || rc=$?
  [ $rc -eq 3 ] && return 3
  if [ $rc -eq 0 ]; then log "sync 완료: 전 청크 소스와 일치" "sync finished: all chunks match the source"; return 0; fi

  log "[4/4] 불일치 청크 재이관" "[4/4] reloading mismatched chunks"
  rc=0; cmd_repair || rc=$?
  [ $rc -eq 0 ] && log "sync 완료: 전 청크 소스와 일치" "sync finished: all chunks match the source"
  return $rc
}

cmd_viewcheck() {
  need_installed
  [ "$(q "SELECT count(*) FROM pg_proc WHERE proname = 'src_${SRC_TYPE}_view_sql'")" != "0" ] || { log "이 소스 종류는 뷰 비교를 지원하지 않음" "view comparison is not supported for this source type"; return 0; }
  [ "$(q "SELECT count(*) FROM pgmover.views WHERE status IN ('done', 'manual')")" != "0" ] || { log "비교할 뷰 없음 (view 먼저)" "no view to compare (run view first)"; return 0; }
  log "뷰 결과 비교 (소스 뷰 <-> target 뷰)" "comparing view results (source <-> target)"
  q "CALL pgmover.check_views()"
  qt "SELECT count(*) FILTER (WHERE v_status = 'ok') AS \"$(t "같음" "same")\", count(*) FILTER (WHERE v_status = 'mismatch') AS \"$(t "다름" "different")\", count(*) FILTER (WHERE v_status = 'error') AS \"$(t "비교 실패" "compare failed")\" FROM pgmover.views WHERE status IN ('done', 'manual')"
  qt "SELECT format('%I.%I', tgt_schema, tgt_view) AS view, v_status AS result, left(v_note, 200) AS note FROM pgmover.views WHERE status IN ('done', 'manual') ORDER BY v_status = 'ok', id"
  [ "$(q "SELECT count(*) FROM pgmover.views WHERE v_status IN ('mismatch', 'error')")" = "0" ]
}

cmd_view() {
  need_installed
  [ "$(q "SELECT count(*) FROM pgmover.views")" != "0" ] || { log "이관할 뷰 없음" "no view to migrate"; return 0; }
  log "뷰 생성 시도 (의존 순서대로 될 때까지 반복)" "creating views (repeated until dependencies are resolved)"
  q "CALL pgmover.run_views()"
  qt "SELECT count(*) FILTER (WHERE status = 'done') AS \"$(t "생성" "created")\", count(*) FILTER (WHERE status = 'manual') AS \"$(t "수동생성" "created manually")\", count(*) FILTER (WHERE status = 'failed') AS \"$(t "실패(수동 필요)" "failed (manual work)")\" FROM pgmover.views"
  if [ "$(q "SELECT count(*) FROM pgmover.views WHERE status = 'failed'")" != "0" ]; then
    qt "SELECT format('%I.%I', tgt_schema, tgt_view) AS view, '[' || sqlstate || '] ' || left(error, 80) AS error FROM pgmover.views WHERE status = 'failed' ORDER BY id"
    q_log WARN "SELECT format('view %I.%I: [%s] %s', tgt_schema, tgt_view, sqlstate, $(one_line error)) FROM pgmover.views WHERE status = 'failed' ORDER BY id LIMIT 30"
    warn 5002 "실패한 뷰는 report 실행 후 <리포트>_manual/views/*.sql 에 원문/변환문/가이드가 있음. 고쳐서 psql -f 로 실행" "for failed views, run report and see <report>_manual/views/*.sql (original, converted SQL and guide). Fix them and run with psql -f"
  fi
}

cmd_resolved() {
  need_installed
  [ $# -ge 1 ] || die 2007 "사용법: resolved <DDL id> [id...]   (report 7번 섹션의 #번호)" "usage: resolved <DDL id> [id...]   (#number in section 7 of the report)"
  local id
  for id in "$@"; do
    [[ "$id" =~ ^[0-9]+$ ]] || die 2007 "id 는 숫자: $id" "id must be a number: $id"
    [ "$(q "UPDATE pgmover.ddl SET status = 'manual' WHERE id = $id AND status = 'failed' RETURNING id")" = "$id" ] \
      && log "#$id 수동 처리 완료로 표시" "#$id marked as done manually" || log "#$id: 실패 상태 DDL 이 아님 (무시)" "#$id: not a failed DDL (ignored)"
  done
}

cmd_status() {
  need_installed
  qt "SELECT count(*) FILTER (WHERE migrate) AS tables, (SELECT count(*) FROM pgmover.tasks) AS chunks,
             (SELECT count(*) FROM pgmover.tasks WHERE status = 'done') AS loaded,
             (SELECT count(*) FROM pgmover.tasks WHERE status = 'failed') AS load_failed,
             (SELECT count(*) FROM pgmover.tasks WHERE v_status = 'ok') AS verified_ok,
             (SELECT count(*) FROM pgmover.tasks WHERE v_status IN ('mismatch', 'error')) AS verify_bad,
             (SELECT count(*) FROM pgmover.ddl WHERE status = 'failed') AS ddl_failed
        FROM pgmover.tables"
  qt "SELECT count(*) FILTER (WHERE status <> 'done') AS \"$(t "남은 청크" "chunks left")\",
             round(extract(epoch FROM avg(finished - started) FILTER (WHERE status = 'done'))) AS \"$(t "청크 평균(초)" "avg sec per chunk")\",
             round(count(*) FILTER (WHERE status <> 'done')
                   * extract(epoch FROM avg(finished - started) FILTER (WHERE status = 'done')) / $JOBS / 60) AS \"$(t "남은 적재 예상(분, JOBS=$JOBS)" "estimated minutes left (JOBS=$JOBS)")\",
             to_char(min(v_at) FILTER (WHERE status = 'done'), 'MM-DD HH24:MI') AS \"$(t "가장 오래된 검증" "oldest verification")\"
        FROM pgmover.tasks"
  qt "SELECT phase, status, count(*) FROM pgmover.ddl GROUP BY 1, 2
      UNION ALL SELECT 'view', status, count(*) FROM pgmover.views GROUP BY 2 ORDER BY 1, 2"
}

cmd_report() {
  need_installed
  local f=${1:-pgmover_report_$(date +%Y%m%d_%H%M%S).txt}
  {
    echo "pgmover $VERSION 리포트  $(date '+%Y-%m-%d %H:%M:%S')"
    echo "source: $SRC_TYPE / schemas: $(q "SELECT pgmover.cfg('schemas')")   target db: $(q "SELECT current_database()")"
    q "SELECT 'oracle SCN 고정 읽기: ' || pgmover.cfg('ora_scn') WHERE pgmover.cfg('ora_scn') IS NOT NULL"
    echo
    echo "== 1. 요약 =="
    qt "SELECT (SELECT count(*) FROM pgmover.tables WHERE migrate) AS \"이관 테이블\",
               (SELECT count(*) FROM pgmover.tables WHERE NOT migrate) AS \"제외 테이블\",
               count(*) AS \"청크\", coalesce(sum(rows), 0) AS \"적재 rows\",
               count(*) FILTER (WHERE status <> 'done') AS \"미적재 청크\",
               count(*) FILTER (WHERE v_status = 'ok') AS \"검증 OK\",
               count(*) FILTER (WHERE v_status IN ('mismatch', 'error')) AS \"검증 불일치\",
               count(*) FILTER (WHERE status = 'done' AND v_status IS NULL) AS \"미검증\",
               (SELECT count(*) FROM pgmover.ddl WHERE status = 'failed') AS \"DDL 실패\"
          FROM pgmover.tasks"
    echo "== 2. 테이블별 결과 =="
    qt "SELECT pgmover.rel(t.id) AS tbl, count(k.id) AS chunks, sum(k.rows) AS loaded,
               sum(k.src_cnt) AS src_cnt, sum(k.tgt_cnt) AS tgt_cnt,
               CASE WHEN count(k.id) = 0 THEN '계획 전'
                    WHEN bool_or(k.status <> 'done') THEN '적재 미완료'
                    WHEN bool_or(k.v_status IN ('mismatch', 'error')) THEN '불일치'
                    WHEN bool_and(k.v_status = 'ok') THEN 'OK(' || min(k.v_mode) || ')'
                    ELSE '미검증' END AS verify,
               round(extract(epoch FROM sum(k.finished - k.started))) AS load_sec
          FROM pgmover.tables t LEFT JOIN pgmover.tasks k ON k.table_id = t.id
         WHERE t.migrate GROUP BY t.id ORDER BY t.tgt_schema, t.tgt_table"
    echo "== 3. 제외된 테이블 =="
    qt "SELECT src_schema || '.' || src_table AS src, note FROM pgmover.tables WHERE NOT migrate ORDER BY 1"
    echo "== 4. 적재 실패 / 검증 불일치 청크 =="
    qt "SELECT k.id AS task, pgmover.rel(k.table_id) AS tbl, pgmover.cond(k.pk_col, k.lo, k.hi, k.split_kind) AS chunk, k.status,
               coalesce(k.v_status, '-') AS verify, k.src_cnt, k.tgt_cnt, coalesce(k.error, k.v_error) AS error
          FROM pgmover.tasks k WHERE k.status <> 'done' OR k.v_status IN ('mismatch', 'error') ORDER BY k.id"
    echo "== 5. 파티션 테이블 =="
    qt "SELECT pgmover.rel(t.id) AS tbl, t.part_type || coalesce('-' || t.sub_type, '') AS type,
               array_to_string(t.part_cols || coalesce(t.sub_cols, '{}'), ',') AS keys,
               count(*) FILTER (WHERE p.lvl = 1) AS parts, count(*) FILTER (WHERE p.lvl = 2) AS subparts
          FROM pgmover.tables t JOIN pgmover.partitions p ON p.table_id = t.id
         WHERE t.migrate GROUP BY t.id ORDER BY 1"
    echo "== 6. 뷰 =="
    qt "SELECT format('%I.%I', tgt_schema, tgt_view) AS view, status,
               coalesce(v_status, '-') AS \"결과 비교\",
               coalesce('[' || sqlstate || '] ' || left(error, 100), left(v_note, 100), '') AS note
          FROM pgmover.views ORDER BY status DESC, 1"
    echo "== 7. 수동 작업 가이드 (실패한 DDL / 뷰) =="
    echo "   * 같은 내용을 SQL 파일로: ${f%.txt}_manual/ddl_failed.sql, ${f%.txt}_manual/views/*.sql"
    echo
    q "SELECT string_agg(format(E'#%s [%s] %s\\n  에러  : [%s] %s\\n  가이드: %s\\n  SQL   : %s\\n',
                               d.id, d.phase, d.object, d.sqlstate, d.error,
                               pgmover.ddl_guide(d.object, d.sqlstate, d.error, d.sql), d.sql), E'\\n' ORDER BY d.id)
         FROM pgmover.ddl d WHERE d.status = 'failed'"
    q "SELECT string_agg(format(E'[view] %s\\n  에러  : [%s] %s\\n  가이드:\\n%s\\n',
                               format('%I.%I', v.tgt_schema, v.tgt_view), v.sqlstate, v.error,
                               regexp_replace(concat_ws(E'\\n', nullif(pgmover.view_hints(v.src_text), ''),
                                                        pgmover.ddl_guide(NULL, v.sqlstate, v.error, NULL)),
                                              '^', '    - ', 'gn')), E'\\n' ORDER BY v.id)
         FROM pgmover.views v WHERE v.status = 'failed'"
    echo "== 8. PL/SQL (자동 변환 안 함. 원본: ${f%.txt}_manual/plsql/, 목록: plsql_summary.txt) =="
    qt "SELECT src_schema AS schema, obj_type AS type, count(*) AS cnt, sum(lines) AS lines,
               count(*) FILTER (WHERE level = '쉬움') AS \"쉬움\", count(*) FILTER (WHERE level = '보통') AS \"보통\",
               count(*) FILTER (WHERE level = '어려움') AS \"어려움\", count(*) FILTER (WHERE level = '원본없음') AS \"원본없음\"
          FROM pgmover.plsql GROUP BY 1, 2 ORDER BY 1, 2"
    echo "== 9. 이슈 (ERROR=이관 제외, WARN=확인, MANUAL=수동 작업, INFO=참고) =="
    qt "SELECT level, object, msg FROM pgmover.issues ORDER BY CASE level WHEN 'ERROR' THEN 1 WHEN 'WARN' THEN 2 WHEN 'MANUAL' THEN 3 ELSE 4 END, object"
  } >"$f"
  log "리포트 저장: $f" "report saved: $f"
  write_manual "${f%.txt}_manual"
}

# 수동 작업 파일 떨구기 (뷰별 SQL, 실패 DDL, 수동 항목 목록, PL/SQL 객체 목록)
write_manual() {
  local dir=$1 name body n=0
  rm -rf "$dir"; mkdir -p "$dir/views"
  while IFS=$'\x1f' read -r -d $'\x1e' name body; do
    [ -n "$name" ] || continue
    [[ "$name" =~ ^[A-Za-z0-9_./\$#-]+$ && "$name" != *..* ]] || { # 한글 등 파일 이름으로 못 쓰는 이름은 번호로 (원래 이름은 파일 첫 줄에 있음)
      case "$name" in plsql/*) name="plsql/obj_$n.sql" ;; *) name="views/view_$n.sql" ;; esac; }
    mkdir -p "$dir/$(dirname "$name")"
    printf '%s\n' "$body" >"$dir/$name"
    n=$((n + 1))
  done < <(px -At -F $'\x1f' -R $'\x1e' -c "SELECT fname, body FROM pgmover.manual_files()"; printf '\x1e')
  if [ "$(q "SELECT count(*) FROM pg_class WHERE oid = to_regclass('pgmover.oc_objects')")" = "1" ]; then
    q "SELECT owner || E'\\t' || object_type || E'\\t' || object_name FROM pgmover.oc_objects ORDER BY 1" >"$dir/plsql_objects.txt"
  fi
  rmdir "$dir/views" 2>/dev/null || true
  local files; files=$(find "$dir" -type f | wc -l)
  log "수동 작업 폴더: $dir (${files}개 파일)" "manual work folder: $dir ($files files)"
}

cmd_cleanup() {
  installed || check_old_name
  installed || die 3001 "pgmover 가 설치되어 있지 않음" "pgmover is not installed in the target database"
  local force=no
  [ "${1:-}" = "--force" ] && force=yes
  if [ "$force" = no ]; then
    local total bad
    total=$(q "SELECT count(*) FROM pgmover.tasks")
    bad=$(q "SELECT count(*) FROM pgmover.tasks WHERE status <> 'done' OR v_status IS DISTINCT FROM 'ok'")
    [ "$total" != "0" ] || die 3011 "이관 이력이 없음. 그래도 지우려면 cleanup --force" "nothing was migrated. To remove anyway: cleanup --force"
    [ "$bad" = "0" ] || die 3012 "적재 미완료/미검증/불일치 청크 ${bad}개 -> 삭제 거부 (verify 먼저, 무시하려면 cleanup --force)" "$bad chunks not loaded, not verified or mismatched -> cleanup refused (run verify first, or cleanup --force)"
    cmd_report "pgmover_final_report_$(date +%Y%m%d_%H%M%S).txt"
  fi
  local ext ext_created
  ext=$(q "SELECT pgmover.cfg('ext')")
  ext_created=$(q "SELECT pgmover.cfg('ext_created', 'no')")
  [[ "$ext" =~ ^[a-z_]+$ ]] || die 3013 "config 의 ext 값이 이상함: $ext" "invalid ext value in config: $ext"
  log "pgmover 제거 (한 트랜잭션. 사용자 객체가 foreign table 을 참조하고 있으면 전체 롤백)" "removing pgmover (one transaction, rolled back if user objects depend on its foreign tables)"
  {
    cat <<'EOF'
DO $$
DECLARE r record;
BEGIN
  -- CASCADE 없이 지움: 사용자 뷰/함수가 stage 테이블을 참조하면 여기서 에러 -> 롤백
  FOR r IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = 'pgmover_stage' AND c.relkind = 'f' LOOP
    EXECUTE format('DROP FOREIGN TABLE pgmover_stage.%I', r.relname);
  END LOOP;
  FOR r IN SELECT DISTINCT t.tgt_schema, k.table_id FROM pgmover.tasks k JOIN pgmover.tables t ON t.id = k.table_id WHERE k.split_kind = 'text' LOOP
    EXECUTE format('DROP INDEX IF EXISTS %I.%I', r.tgt_schema, 'pgmover_tx_' || r.table_id);
  END LOOP;
END $$;
DROP SCHEMA pgmover_stage;
DROP SCHEMA pgmover CASCADE;
DROP SERVER pgmover_src CASCADE;
EOF
    # 이 툴이 만든 확장만 제거 (다른 객체가 쓰고 있으면 에러 -> 롤백)
    if [ "$ext_created" = yes ]; then echo "DROP EXTENSION $ext;"; fi
  } | px -1 -f - >/dev/null || die 3014 "제거 실패 (롤백됨)" "cleanup failed (rolled back)"
  log "제거 완료. 남은 흔적 확인:" "cleanup finished. Remaining objects:"
  qt "SELECT (SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pgmover%') AS schemas,
             (SELECT count(*) FROM pg_foreign_server WHERE srvname = 'pgmover_src') AS servers,
             (SELECT count(*) FROM pg_extension WHERE extname = '$ext') AS \"$ext\""
  [ "$ext_created" = yes ] || log "$ext 확장은 설치 전부터 있었으므로 남겨둠" "extension $ext existed before the install, so it was kept"
  log "OS 에 설치한 FDW 바이너리/클라이언트 라이브러리는 직접 제거" "remove FDW binaries and client libraries installed on the OS yourself"
}

cmd_run() {
  installed || cmd_install
  cmd_analyze
  cmd_schema
  local rc=0
  cmd_data || rc=$?
  [ $rc -eq 3 ] && { log "마감으로 중단 -> 다음에 run(또는 data) 을 다시 실행하면 남은 청크부터" "stopped by deadline -> run again (or data) to continue with the remaining chunks"; exit 3; }
  [ $rc -eq 0 ] || die 3015 "데이터 이관 실패 -> 중단" "data migration failed -> stopped"
  run_ddl_phase post1 "PK/UK/인덱스/CHECK/시퀀스/default/identity/코멘트 생성" "creating PK/UK/indexes/CHECK/sequences/defaults/identity/comments"
  cmd_verify "$VERIFY_MODE" || rc=$?
  [ $rc -eq 3 ] && { log "마감으로 검증 중단 -> verify 를 다시 실행" "verification stopped by deadline -> run verify again"; exit 3; }
  [ $rc -eq 0 ] || { cmd_report; die 4004 "정합성 검증 실패 -> FK 생성 전 중단 (diff / repair 후 fk, report)" "verification failed -> stopped before creating foreign keys (diff / repair, then fk and report)"; }
  run_ddl_phase post2 "FK 생성" "creating foreign keys"
  cmd_view
  cmd_viewcheck || warn 5003 "결과가 다르거나 비교 못 한 뷰가 있음 -> 리포트 6번 확인" "some views differ or could not be compared -> see section 6 of the report"
  cmd_report
  log "완료. 리포트(수동 작업 가이드) 확인 후 문제 없으면: $PROG cleanup" "finished. Check the report, and if it is fine: $PROG cleanup"
}

shift     # 명령 이름은 위에서 cmd 에 넣어 둠
to_log INFO "start pgmover $VERSION command=$cmd${*:+ args=$*} target=${PGHOST:-local}:${PGPORT:-5432}/$(case "${PGDATABASE:-}" in *=*|*://*) echo "(conninfo)" ;; *) echo "${PGDATABASE:-}" ;; esac) source=$SRC_TYPE schemas=${SRC_SCHEMAS:-}"
# 마감 옵션은 어느 위치에 와도 됨 (conf 의 UNTIL / MAX_MINUTES / STOP_BEFORE_MIN 보다 우선)
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --until)          [ $# -ge 2 ] || die 2008 "--until 값 필요" "--until needs a value"; UNTIL=$2; shift 2 ;;
    --until=*)        UNTIL=${1#*=}; shift ;;
    --max-minutes)    [ $# -ge 2 ] || die 2008 "--max-minutes 값 필요" "--max-minutes needs a value"; MAX_MINUTES=$2; shift 2 ;;
    --max-minutes=*)  MAX_MINUTES=${1#*=}; shift ;;
    --stop-before)    [ $# -ge 2 ] || die 2008 "--stop-before 값 필요" "--stop-before needs a value"; STOP_BEFORE_MIN=$2; shift 2 ;;
    --stop-before=*)  STOP_BEFORE_MIN=${1#*=}; shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}
case "$cmd" in data|verify|repair|sync|run) set_deadline ;; esac
check_target

case "$cmd" in
  install) cmd_install ;;
  analyze) cmd_analyze ;;
  schema)  cmd_schema ;;
  data)    cmd_data ;;
  sync)    cmd_sync ;;
  index)   run_ddl_phase post1 "PK/UK/인덱스/CHECK/시퀀스/default/identity/코멘트 생성" "creating PK/UK/indexes/CHECK/sequences/defaults/identity/comments" ;;
  verify)  cmd_verify "$@" ;;
  diff)    cmd_diff "$@" ;;
  repair)  cmd_repair ;;
  fk)      run_ddl_phase post2 "FK 생성" "creating foreign keys" ;;
  view)    cmd_view ;;
  viewcheck) cmd_viewcheck ;;
  status)  cmd_status ;;
  resolved) cmd_resolved "$@" ;;
  report)  cmd_report "$@" ;;
  cleanup) cmd_cleanup "$@" ;;
  run)     cmd_run ;;
esac
FINISHED=yes
