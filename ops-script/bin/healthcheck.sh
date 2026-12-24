#!/bin/sh
# ============================================================================
# healthcheck.sh
#   Amazon ECS on AWS Fargate 共通ヘルスチェックスクリプト
#   配置先: /opt/ops-script/bin/healthcheck.sh
#
# 方針:
#   - POSIX sh 互換 (#!/bin/sh)。Bash 固有構文は使用しない。
#   - `set -e` は使用しない。最初の失敗で終了せず、適用対象の全チェックを
#     実施してから最終終了コードを返す(原因調査を容易にするため)。
#   - `set -u` も使用しない。条件付き変数(REPORT_EFS_MOUNT_PATH 等)を
#     途中終了させずに安全に扱うため、参照は必ず "${VAR:-}" 既定値展開で行う。
#   - 一時ファイルを作らない。EFS へ書き込まない。本文/ディレクトリ内容は
#     ログへ出さない。認証情報等は一切出力しない。
#     (例外: 連続NG回数だけは /dev/shm(メモリ上)に置く。NG の間だけ存在する)
#   - 正常: exit 0 / 異常: exit 1
#
# 異常時の JVM 終了:
#   EFS または JBoss HTTP 疎通の NG が JVM_KILL_THRESHOLD 回続いたら、自コンテナの
#   JBoss EAP の JVM を終了させる(SIGTERM → 残っていれば SIGKILL)。
#   JVM が終わると standalone.sh(PID 1)も終わってコンテナが停止し、essential な
#   コンテナの停止として ECS がタスク全体を止める。
#   - front / back のどちらで動いても、落とすのは自コンテナの JVM だけ。
#   - 必須環境変数の不足だけでは落とさない(設定ミスであり、落としても直らない)。
#   - JVM の起動引数にはパスワードが含まれるため、コマンドラインは一切出力しない。
#
# 調整用の環境変数(任意。タスク定義の environment で指定):
#   JVM_KILL_THRESHOLD      何回連続の NG で落とすか。既定 3 (ECS の retries と同じ)
#                           1 = 最初の NG で落とす / 0 = 落とさない
#   JVM_KILL_GRACE_SECONDS  JVM の起動からこの秒数は落とさず、回数にも数えない。
#                           既定 240 (front/back の startPeriod の長いほう)
#   JVM_KILL_DEADLINE       スクリプト開始からこの秒数で SIGTERM の待ちを打ち切り、
#                           SIGKILL を送る。既定 8 (ECS の timeout=10 より短くする)
# ============================================================================

# ---- 定数 ------------------------------------------------------------------
SPECIAL_SERVICES="intraweb interapi sfapi"  # 帳票EFSチェックを要する特殊サービス名(ハイフン有無は無視して比較)
FRONT_COMPONENT="front"         # フロントを表すコンポーネント名(完全一致)
JBOSS_URL="http://localhost:18080/eap"
CURL_CONNECT_TIMEOUT=3          # 接続確立タイムアウト(秒)
CURL_MAX_TIME=5                 # リクエスト全体タイムアウト(秒)
EFS_READ_TIMEOUT=2              # EFS 1か所あたりの読み取りタイムアウト(秒)
JBOSS_MAIN_CLASS="org.jboss.as.standalone"  # standalone.sh が java に渡す起動モジュール名
STATE_FILE_NAME="healthcheck-jvm-ng"        # 連続NG回数の置き場所(/dev/shm、不可なら /tmp)

# 環境変数の値が0以上の整数ならその値、そうでなければ既定値を返す
uint_or_default() {
    case "$1" in
        ''|*[!0-9]*) printf '%s' "$2" ;;
        *)           printf '%s' "$1" ;;
    esac
}
KILL_THRESHOLD=$(uint_or_default "${JVM_KILL_THRESHOLD:-}" 3)
KILL_GRACE=$(uint_or_default "${JVM_KILL_GRACE_SECONDS:-}" 240)
KILL_DEADLINE=$(uint_or_default "${JVM_KILL_DEADLINE:-}" 8)
STARTED_AT=$(date +%s)

# ---- 特殊サービス判定 ------------------------------------------------------
# SERVICE_NAME からハイフンを除去し、SPECIAL_SERVICES のいずれかと一致するか判定。
# (intra-web/intraweb, inter-api/interapi, sf-api/sfapi をいずれも同一視する)
is_special_service() {
    _name=$(printf '%s' "${SERVICE_NAME:-}" | tr -d '-')
    for _s in $SPECIAL_SERVICES; do
        if [ "$_name" = "$_s" ]; then
            return 0
        fi
    done
    return 1
}

# ---- 集約結果 (0=OK, 1=NG) -------------------------------------------------
OVERALL=0
KILL_REASON=""      # JVM を落とす対象になる NG のチェック名(カンマ区切り)

add_kill_reason() {
    KILL_REASON="${KILL_REASON:+${KILL_REASON},}$1"
}

# ---- ログ出力 --------------------------------------------------------------
# 形式: [<UTC-ISO8601>] [<LEVEL>] service=<...> component=<...> check=<...> result=<OK|NG|SKIP> reason="<...>"
# すべて標準エラー出力へ(最終総合結果のみ後段で標準出力にも出す)。
log() {
    _level=$1
    _check=$2
    _result=$3
    _reason=$4
    _ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
    printf '[%s] [%s] service=%s component=%s check=%s result=%s reason="%s"\n' \
        "${_ts:-unknown}" "$_level" "${SERVICE_NAME:-}" "${COMPORMENT_NAME:-}" \
        "$_check" "$_result" "$_reason" >&2
}

# ---- ディレクトリ実読み取りチェック ----------------------------------------
# 存在 → ディレクトリ判定 → 読み取り権限 → ls による実I/O読み取り
# 空ディレクトリでも ls が成功すれば正常。内容はログへ出さない(>/dev/null)。
# EFS に届かないと I/O は返らずに止まるため、存在判定も含めて別プロセスで実行し、
# timeout で打ち切る(本体が止まると、後段の JVM 終了まで進めなくなる)。
check_dir_read() {
    _path=$1
    _check=$2

    if [ -z "$_path" ]; then
        log ERROR "$_check" NG "mount path variable is empty"
        return 1
    fi
    timeout -s KILL "$EFS_READ_TIMEOUT" sh -c '
        [ -e "$1" ] || exit 11
        [ -d "$1" ] || exit 12
        [ -r "$1" ] || exit 13
        # 実際のディレクトリエントリ読み取り。パーミッション属性だけでなく
        # 実 I/O を検証する。出力は破棄しファイル名等はログに残さない。
        ls -a -- "$1" >/dev/null 2>&1 || exit 14
    ' sh "$_path" 2>/dev/null
    _dir_rc=$?
    case "$_dir_rc" in
        0)  log INFO "$_check" OK "directory read succeeded"
            return 0 ;;
        11) log ERROR "$_check" NG "path does not exist" ;;
        12) log ERROR "$_check" NG "path is not a directory" ;;
        13) log ERROR "$_check" NG "path is not readable (permission attribute)" ;;
        14) log ERROR "$_check" NG "directory read failed (permission/IO/mount error)" ;;
        137) log ERROR "$_check" NG "directory read timed out after ${EFS_READ_TIMEOUT}s (mount not responding)" ;;
        *)  log ERROR "$_check" NG "directory read could not be executed rc=${_dir_rc}" ;;
    esac
    return 1
}

# ---- JBoss EAP HTTP 疎通チェック --------------------------------------------
# curl の終了コードと HTTP ステータスを別々に保持し、両方を評価する。
# リダイレクトは追跡しない(-L を付けない)。本文は /dev/null へ破棄。
check_jboss_http() {
    _url=$1

    # -s: 進捗非表示 / -o /dev/null: 本文破棄 / -w: HTTPコードのみ取得
    _http_code=$(curl -s -o /dev/null -w '%{http_code}' \
        --connect-timeout "$CURL_CONNECT_TIMEOUT" \
        --max-time "$CURL_MAX_TIME" \
        "$_url" 2>/dev/null)
    _curl_rc=$?

    # 1) curl 自体の失敗(名前解決失敗/接続拒否/タイムアウト/TLS等)
    if [ "$_curl_rc" -ne 0 ]; then
        log ERROR jboss-http NG "curl error curl_rc=${_curl_rc} http_code=${_http_code:-none}"
        return 1
    fi

    # 2) HTTP コードが3桁の数値であることを厳密に確認(不正値で数値比較させない)
    case "$_http_code" in
        ''|*[!0-9]*)
            log ERROR jboss-http NG "invalid http code (non-numeric): ${_http_code:-empty}"
            return 1
            ;;
    esac
    if [ "$(printf '%s' "$_http_code" | wc -c)" -ne 3 ]; then
        log ERROR jboss-http NG "invalid http code (not 3 digits): ${_http_code}"
        return 1
    fi

    # 3) 000 はここで数値評価上 200 未満となり NG。200-399 のみ OK。
    if [ "$_http_code" -ge 200 ] && [ "$_http_code" -le 399 ]; then
        log INFO jboss-http OK "http_code=${_http_code}"
        return 0
    fi

    log ERROR jboss-http NG "http_code=${_http_code} out of 2xx/3xx range"
    return 1
}

# ---- 必須環境変数チェック --------------------------------------------------
check_required_env() {
    _rc=0

    if [ -z "${SERVICE_NAME:-}" ]; then
        log ERROR required-env NG "SERVICE_NAME is unset or empty"
        _rc=1
    fi
    if [ -z "${COMPORMENT_NAME:-}" ]; then
        log ERROR required-env NG "COMPORMENT_NAME is unset or empty"
        _rc=1
    fi
    if [ -z "${LOG_EFS_MOUNT_PATH:-}" ]; then
        log ERROR required-env NG "LOG_EFS_MOUNT_PATH is unset or empty"
        _rc=1
    fi

    # 特殊サービス(ハイフン有無は無視)かつ front の場合のみ REPORT_EFS_MOUNT_PATH を必須検証。
    # (欠落によって帳票EFSチェックが誤ってスキップされ NG を見逃す事故を防ぐ)
    if is_special_service && \
       [ "${COMPORMENT_NAME:-}" = "$FRONT_COMPONENT" ]; then
        if [ -z "${REPORT_EFS_MOUNT_PATH:-}" ]; then
            log ERROR required-env NG "REPORT_EFS_MOUNT_PATH is required for ${SERVICE_NAME:-}/${FRONT_COMPONENT} but unset or empty"
            _rc=1
        fi
    fi

    if [ "$_rc" -eq 0 ]; then
        log INFO required-env OK "all required environment variables present"
    fi
    return "$_rc"
}

# ---- JBoss EAP の JVM 終了 ---------------------------------------------------
# JVM 終了に関するログ。ヘルスチェックの出力は awslogs に流れないため、PID 1 の
# 標準出力にも書き、落とした理由を CloudWatch Logs に残す(書けなくても続行)。
# 標準エラー出力は使えない。standalone.sh が `wait ... 2>/dev/null` で JVM を待つ間、
# PID 1 の fd 2 は /dev/null を指しているため。
log_kill() {
    log "$1" jvm-kill "$2" "$3"
    _line=$(log "$1" jvm-kill "$2" "$3" 2>&1)
    timeout -s KILL 1 sh -c 'printf "%s\n" "$1" >/proc/1/fd/1' sh "$_line" 2>/dev/null
}

# 指定 PID が自コンテナの JBoss EAP サーバーの JVM かを判定する。
# 実行ファイル名が java で、引数の1つが起動モジュール名と完全一致するものだけを対象に
# する(standalone.sh 自身や、jboss-cli.sh などほかの java は対象外)。
# 終了済み(ゾンビ)は cmdline が空になるため対象外になる。
is_jboss_jvm() {
    _nl='
'
    _args=$({ tr '\0' '\n' <"/proc/$1/cmdline"; } 2>/dev/null)
    _exe=${_args%%"$_nl"*}
    [ "${_exe##*/}" = "java" ] || return 1
    case "${_nl}${_args}${_nl}" in
        *"${_nl}${JBOSS_MAIN_CLASS}${_nl}"*) ;;
        *) return 1 ;;
    esac
    # pidMode=task ではほかのコンテナの JVM も見えるため、マウント名前空間が違えば除く
    _own_ns=$(readlink /proc/self/ns/mnt 2>/dev/null)
    _jvm_ns=$(readlink "/proc/$1/ns/mnt" 2>/dev/null)
    if [ -n "$_own_ns" ] && [ -n "$_jvm_ns" ] && [ "$_own_ns" != "$_jvm_ns" ]; then
        return 1
    fi
    return 0
}

# 自コンテナの JBoss EAP の JVM の PID を出力する(ps/pgrep が無いイメージでも動くよう /proc を直接読む)。
find_jboss_jvm() {
    for _proc in /proc/[0-9]*; do
        if is_jboss_jvm "${_proc#/proc/}"; then
            printf '%s' "${_proc#/proc/}"
            return 0
        fi
    done
    return 1
}

# プロセスの開始時刻(OS 起動からの経過 1/100 秒)。/proc/<pid>/stat の22番目の項目。
# 2番目の項目(コマンド名)は空白や括弧を含み得るので、最後の ")" より後ろを数える。
start_ticks() {
    { read -r _stat <"/proc/$1/stat"; } 2>/dev/null || return 1
    set -- ${_stat##*) }
    [ "$#" -ge 20 ] || return 1
    shift 19
    printf '%s' "$1"
}

# 連続NG回数を1つ進めて NG_COUNT に入れる。JVM が入れ替わっていたら1から数え直す。
count_ng() {
    _jvm_id=$1
    for _dir in /dev/shm /tmp; do
        _file="${_dir}/${STATE_FILE_NAME}"
        _saved_id=""
        _saved_count=0
        { read -r _saved_id _saved_count <"$_file"; } 2>/dev/null
        NG_COUNT=1
        if [ "$_saved_id" = "$_jvm_id" ]; then
            NG_COUNT=$(( $(uint_or_default "$_saved_count" 0) + 1 ))
        fi
        if { printf '%s %s\n' "$_jvm_id" "$NG_COUNT" >"$_file"; } 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

reset_ng_count() {
    for _dir in /dev/shm /tmp; do
        if [ -e "${_dir}/${STATE_FILE_NAME}" ]; then
            rm -f -- "${_dir}/${STATE_FILE_NAME}" 2>/dev/null
        fi
    done
}

# JVM が消えるか、スクリプト開始から $1 秒たつまで待つ。消えたら 0 を返す。
wait_jvm_exit() {
    while :; do
        _pid=$(find_jboss_jvm) || return 0
        [ $(( $(date +%s) - STARTED_AT )) -lt "$1" ] || return 1
        sleep 0.2
    done
}

terminate_jboss_jvm() {
    if [ "$KILL_THRESHOLD" -eq 0 ]; then
        log INFO jvm-kill SKIP "disabled (JVM_KILL_THRESHOLD=0)"
        return
    fi

    _pid=$(find_jboss_jvm)
    if [ -z "$_pid" ]; then
        log WARN jvm-kill SKIP "JBoss EAP JVM not found in this container"
        return
    fi
    _ticks=$(start_ticks "$_pid")
    { read -r _uptime _rest </proc/uptime; } 2>/dev/null
    _age=$(( ${_uptime%%.*} - ${_ticks:-0} / 100 ))

    # 起動中(または back の起動待ち)の JVM は落とさず、ECS の startPeriod/retries に任せる
    if [ "$_age" -lt "$KILL_GRACE" ]; then
        log INFO jvm-kill SKIP "pid=${_pid} started ${_age}s ago (grace ${KILL_GRACE}s)"
        return
    fi

    # 一時的な失敗では落とさない
    if [ "$KILL_THRESHOLD" -gt 1 ]; then
        if ! count_ng "${_pid}:${_ticks}"; then
            log_kill ERROR NG "cannot record failure count in /dev/shm or /tmp; JVM is left to ECS retries"
            return
        fi
        if [ "$NG_COUNT" -lt "$KILL_THRESHOLD" ]; then
            log INFO jvm-kill SKIP "pid=${_pid} consecutive failures ${NG_COUNT}/${KILL_THRESHOLD}"
            return
        fi
    fi

    log_kill ERROR NG "sending SIGTERM to JBoss EAP JVM pid=${_pid} cause=${KILL_REASON}"
    kill -TERM "$_pid" 2>/dev/null
    if ! wait_jvm_exit "$KILL_DEADLINE"; then
        # バックエンドや EFS の応答待ちで正常停止が終わらない場合はここで強制終了する
        log_kill ERROR NG "JVM still running; sending SIGKILL pid=${_pid}"
        kill -KILL "$_pid" 2>/dev/null
        if ! wait_jvm_exit $(( $(date +%s) - STARTED_AT + 1 )); then
            log_kill ERROR NG "JVM pid=${_pid} could not be killed (no permission, or the JVM itself is PID 1)"
            return
        fi
    fi
    # 通常は JVM の終了と同時にコンテナが止まり、ここより先は実行されない
    log_kill ERROR NG "JBoss EAP JVM terminated"
}

# ============================================================================
# メイン処理
# ============================================================================

# 1) 必須環境変数
check_required_env || OVERALL=1

# 2) ログ用EFS読み取り(適用対象の全コンテナで必ず実施)
if ! check_dir_read "${LOG_EFS_MOUNT_PATH:-}" log-efs; then
    OVERALL=1
    [ -n "${LOG_EFS_MOUNT_PATH:-}" ] && add_kill_reason log-efs
fi

# 3) 帳票用EFS読み取り(SERVICE_NAME が特殊サービス かつ COMPORMENT_NAME=front のみ)
if is_special_service && \
   [ "${COMPORMENT_NAME:-}" = "$FRONT_COMPONENT" ]; then
    if ! check_dir_read "${REPORT_EFS_MOUNT_PATH:-}" report-efs; then
        OVERALL=1
        [ -n "${REPORT_EFS_MOUNT_PATH:-}" ] && add_kill_reason report-efs
    fi
else
    log INFO report-efs SKIP "not one of (${SPECIAL_SERVICES})/${FRONT_COMPONENT}"
fi

# 4) JBoss EAP HTTP 疎通(COMPORMENT_NAME=front のみ)
if [ "${COMPORMENT_NAME:-}" = "$FRONT_COMPONENT" ]; then
    if ! check_jboss_http "$JBOSS_URL"; then
        OVERALL=1
        add_kill_reason jboss-http
    fi
else
    log INFO jboss-http SKIP "component is not ${FRONT_COMPONENT}"
fi

# ---- 総合結果 --------------------------------------------------------------
if [ "$OVERALL" -eq 0 ]; then
    reset_ng_count
    log INFO overall OK "all applicable checks passed"
    printf 'HEALTHCHECK OK\n'
    exit 0
fi

log ERROR overall NG "one or more applicable checks failed"
printf 'HEALTHCHECK NG\n'

# ---- 異常時の JVM 終了(EFS / JBoss HTTP 疎通の NG のみ) -----------------------
if [ -n "$KILL_REASON" ]; then
    terminate_jboss_jvm
fi
exit 1
