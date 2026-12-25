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
#   - EFS へ書き込まない。本文/ディレクトリ内容は
#     ログへ出さない。認証情報等は一切出力しない。
#     (例外: 連続NG回数だけは /dev/shm(メモリ上、不可なら /tmp)に置く。NG の間だけ存在する。
#      書き込みは同じディレクトリに mktemp で作った一時ファイルを mv で置き換える)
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
#   JVM_KILL_DEADLINE       SIGTERM を送ってからこの秒数で待ちを打ち切り、
#                           SIGKILL を送る。既定 8
#                           (チェック本体の実行時間はこの秒数に含めない。
#                            チェックに時間がかかった回でも SIGTERM の猶予を
#                            確保するため。旧版はスクリプト開始起点だった)
#   JBOSS_URL               JBoss HTTP チェックの URL(front のみ実施)。
#                           既定は http://localhost:18080/eap
# ============================================================================

# ---- 定数 ------------------------------------------------------------------
SPECIAL_SERVICES="intraweb interapi sfapi"  # 帳票EFSチェックを要する特殊サービス名(ハイフン有無は無視して比較)
FRONT_COMPONENT="front"         # フロントを表すコンポーネント名(完全一致)
# 環境変数 JBOSS_URL が指定されていればそちらを優先する
JBOSS_URL="${JBOSS_URL:-http://localhost:18080/eap}"
CURL_CONNECT_TIMEOUT=3          # 接続確立タイムアウト(秒)
CURL_MAX_TIME=5                 # リクエスト全体タイムアウト(秒)
EFS_READ_TIMEOUT=2              # EFS 1か所あたりの読み取りタイムアウト(秒)
JBOSS_MAIN_CLASS="org.jboss.as.standalone"  # standalone.sh が java に渡す起動モジュール名
STATE_FILE_NAME="healthcheck-jvm-ng"        # 連続NG回数の置き場所(/dev/shm、不可なら /tmp)

# 環境変数の値が0以上の整数なら先頭0を除いた10進整数、そうでなければ既定値を返す
uint_or_default() {
    case "$1" in
        ''|*[!0123456789]*) printf '%s' "$2" ;;
        *)
            _val=$1
            while [ "${_val#0}" != "$_val" ] && [ -n "${_val#0}" ]; do
                _val=${_val#0}
            done
            # 桁が大きすぎる値は [ の整数比較がエラーになり判定が飛ぶため、既定値にする。
            # 上限を9桁にすると date +%s(10桁)や長期稼働ホストの開始tickまで既定値になり、
            # SIGTERM の待ちが即座に打ち切られるため、符号付き64bitで扱える18桁までを受け入れる
            if [ "${#_val}" -gt 18 ]; then
                printf '%s' "$2"
            else
                printf '%s' "$_val"
            fi
            ;;
    esac
}
KILL_THRESHOLD=$(uint_or_default "${JVM_KILL_THRESHOLD:-}" 3)
KILL_GRACE=$(uint_or_default "${JVM_KILL_GRACE_SECONDS:-}" 240)
KILL_DEADLINE=$(uint_or_default "${JVM_KILL_DEADLINE:-}" 8)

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
    _dir_check=$2

    if [ -z "$_path" ]; then
        log ERROR "$_dir_check" NG "mount path variable is empty"
        return 1
    fi
    # UBI 9 の /bin/sh(bash) では timeout -s KILL がタイムアウト時に自身へ SIGKILL を送るため、
    # 直接実行すると親シェルが stderr に "Killed" メッセージを出力してしまう。
    # サブシェルで通常 exit として受け止めて抑制し、かつ I/O 判定を子プロセス側へ分離して
    # NFS/EFS ハング時にも timeout が確実に返れるようにする。
    ( timeout -s KILL "$EFS_READ_TIMEOUT" sh -c '
        (
            [ -e "$1" ] || exit 11
            [ -d "$1" ] || exit 12
            [ -r "$1" ] || exit 13
            # 実際のディレクトリエントリ読み取り。パーミッション属性だけでなく
            # 実 I/O を検証する。出力は破棄しファイル名等はログに残さない。
            ls -f -- "$1" >/dev/null 2>&1 || exit 14
        ) &
        wait $!
    ' sh "$_path"; exit $? ) 2>/dev/null
    _dir_rc=$?
    case "$_dir_rc" in
        0)  log INFO "$_dir_check" OK "directory read succeeded"
            return 0 ;;
        11) log ERROR "$_dir_check" NG "path does not exist" ;;
        12) log ERROR "$_dir_check" NG "path is not a directory" ;;
        13) log ERROR "$_dir_check" NG "path is not readable (permission attribute)" ;;
        14) log ERROR "$_dir_check" NG "directory read failed (permission/IO/mount error)" ;;
        124|137) log ERROR "$_dir_check" NG "directory read timed out after ${EFS_READ_TIMEOUT}s (mount not responding)" ;;
        *)  log ERROR "$_dir_check" NG "directory read could not be executed rc=${_dir_rc}" ;;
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
        --noproxy '*' \
        --connect-timeout "$CURL_CONNECT_TIMEOUT" \
        --max-time "$CURL_MAX_TIME" \
        -- "$_url" 2>/dev/null)
    _curl_rc=$?

    # 1) curl 自体の失敗(名前解決失敗/接続拒否/タイムアウト/TLS等)
    if [ "$_curl_rc" -ne 0 ]; then
        log ERROR jboss-http NG "curl error curl_rc=${_curl_rc} http_code=${_http_code:-none}"
        return 1
    fi

    # 2) HTTP コードが3桁の数値であることを厳密に確認(不正値で数値比較させない)
    case "$_http_code" in
        ''|*[!0123456789]*)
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
    _line=$(log "$1" jvm-kill "$2" "$3" 2>&1)
    printf '%s\n' "$_line" >&2
    ( timeout -s KILL 1 sh -c 'printf "%s\n" "$1" >>/proc/1/fd/1' sh "$_line"; exit $? ) 2>/dev/null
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
    # pidMode=task ではほかのコンテナの JVM も見えるため、マウント名前空間が違えば除く。
    # CAP_SYS_PTRACE がない root 等では同一コンテナ内の別 UID プロセスの /proc/<pid>/ns/mnt を
    # 読めないため、読めない場合は ptrace 権限不要な /proc/<pid>/mountinfo の先頭行
    # (ルートマウントの mount ID 等)で同一マウント名前空間かを判定する。
    _own_ns=$(readlink /proc/self/ns/mnt 2>/dev/null)
    _jvm_ns=$(readlink "/proc/$1/ns/mnt" 2>/dev/null)
    if [ -n "$_own_ns" ]; then
        if [ -n "$_jvm_ns" ]; then
            [ "$_own_ns" = "$_jvm_ns" ] || return 1
        else
            _own_mi=""
            _jvm_mi=""
            { read -r _own_mi </proc/self/mountinfo; } 2>/dev/null
            { read -r _jvm_mi <"/proc/$1/mountinfo"; } 2>/dev/null
            if [ -z "$_own_mi" ] || [ "$_own_mi" != "$_jvm_mi" ]; then
                return 1
            fi
        fi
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
    case "$_stat" in
        *') '*) ;;
        *) return 1 ;;
    esac
    # 単語分割だけが目的のため、パス名展開(glob)は無効化しておく
    set -f
    set -- ${_stat##*) }
    set +f
    [ "$#" -ge 20 ] || return 1
    shift 19
    case "$1" in
        ''|*[!0123456789]*) return 1 ;;
    esac
    printf '%s' "$1"
}

# 連続NG回数を1つ進めて NG_COUNT に入れる。JVM が入れ替わっていたら1から数え直す。
# 読み取りは全保存先を確認して対象 JVM の最大回数を採用し、書き込みは最初に書けた場所を使う。
# (保存先が途中で切り替わった際に、古い側の値でカウントが頭打ち・リセットされるのを防ぐため)
count_ng() {
    _jvm_id=$1
    _max_count=0
    for _dir in /dev/shm /tmp; do
        _file="${_dir}/${STATE_FILE_NAME}"
        # シンボリックリンクと、通常ファイルでないもの(ディレクトリ/FIFO/ソケット等)は使わない
        # (FIFO は read が書き込み側を待って止まってしまうため)
        if [ -L "$_file" ]; then
            continue
        fi
        if [ -e "$_file" ] && [ ! -f "$_file" ]; then
            continue
        fi
        _saved_id=""
        _saved_count=""
        if { read -r _saved_id _saved_count <"$_file" || [ -n "$_saved_id" ]; } 2>/dev/null; then
            if [ "$_saved_id" = "$_jvm_id" ]; then
                _cur_count=$(uint_or_default "$_saved_count" 0)
                if [ "$_cur_count" -gt "$_max_count" ]; then
                    _max_count=$_cur_count
                fi
            fi
        fi
    done
    NG_COUNT=$(( _max_count + 1 ))
    _written_dir=""
    for _dir in /dev/shm /tmp; do
        _file="${_dir}/${STATE_FILE_NAME}"
        if [ -L "$_file" ]; then
            continue
        fi
        if [ -e "$_file" ] && [ ! -f "$_file" ]; then
            continue
        fi
        _tmp=$(mktemp "${_dir}/.${STATE_FILE_NAME}.XXXXXX" 2>/dev/null) || continue
        if { printf '%s %s\n' "$_jvm_id" "$NG_COUNT" >"$_tmp"; } 2>/dev/null && \
           mv -fT -- "$_tmp" "$_file" 2>/dev/null; then
            _written_dir=$_dir
            break
        fi
        rm -f -- "$_tmp" 2>/dev/null
    done
    if [ -z "$_written_dir" ]; then
        return 1
    fi
    # 別の保存先に残った古い通常ファイルは掃除しておく(消せなくても読み取り側で最大値を採る)
    for _dir in /dev/shm /tmp; do
        [ "$_dir" = "$_written_dir" ] && continue
        _file="${_dir}/${STATE_FILE_NAME}"
        if [ ! -L "$_file" ] && [ -f "$_file" ]; then
            rm -f -- "$_file" 2>/dev/null
        fi
    done
    return 0
}

reset_ng_count() {
    for _dir in /dev/shm /tmp; do
        _file="${_dir}/${STATE_FILE_NAME}"
        # 通常ファイルとシンボリックリンクだけを消す(ディレクトリ等には rm -f を実行しない)
        if [ -f "$_file" ] || [ -L "$_file" ]; then
            rm -f -- "$_file" 2>/dev/null
        fi
    done
}

# 単調増加時刻を 1/100 秒(センチ秒)単位の整数で返す。
# /proc/uptime が読めない場合は date +%s * 100 にフォールバックする。
monotonic_cs() {
    _up=""
    if { read -r _up _up_rest </proc/uptime; } 2>/dev/null; then
        _up_sec=$(uint_or_default "${_up%%.*}" "")
        if [ -n "$_up_sec" ] && [ "${#_up_sec}" -le 16 ]; then
            case "$_up" in
                *.*)
                    _up_frac=${_up#*.}
                    case "$_up_frac" in
                        [0123456789][0123456789]*)
                            _up_frac=$(uint_or_default "${_up_frac%"${_up_frac#??}"}" 0)
                            ;;
                        [0123456789])
                            _up_frac=$(( _up_frac * 10 ))
                            ;;
                        *)
                            _up_frac=0
                            ;;
                    esac
                    ;;
                *)
                    _up_frac=0
                    ;;
            esac
            printf '%s' "$(( _up_sec * 100 + _up_frac ))"
            return 0
        fi
    fi
    _epoch=$(uint_or_default "$(date +%s 2>/dev/null)" "")
    if [ -n "$_epoch" ] && [ "${#_epoch}" -le 16 ]; then
        printf '%s' "$(( _epoch * 100 ))"
        return 0
    fi
    return 1
}

# 指定 PID が同じ開始時刻の自コンテナ JBoss EAP JVM かを確認する(PID 再利用対策)
is_same_jboss_jvm() {
    is_jboss_jvm "$1" || return 1
    _cur_ticks=$(start_ticks "$1") || return 1
    [ "$_cur_ticks" = "$2" ]
}

# 対象 JVM($1:$2) が消えるか、呼び出し時点から $3 秒たつまで待つ。消えたら 0 を返す。
wait_jvm_exit() {
    _wait_pid=$1
    _wait_ticks=$2
    _wait_sec=$3
    if [ "${#_wait_sec}" -le 16 ]; then
        _wait_limit_cs=$(( _wait_sec * 100 ))
    else
        _wait_limit_cs=999999999999999900
    fi
    _wait_start_cs=$(monotonic_cs)
    _wait_loops=0
    while :; do
        is_same_jboss_jvm "$_wait_pid" "$_wait_ticks" || return 0
        if [ -n "$_wait_start_cs" ]; then
            _wait_now_cs=$(monotonic_cs)
            if [ -n "$_wait_now_cs" ] && [ "$_wait_now_cs" -ge "$_wait_start_cs" ]; then
                [ $(( _wait_now_cs - _wait_start_cs )) -lt "$_wait_limit_cs" ] || return 1
            else
                [ $(( _wait_loops * 20 )) -lt "$_wait_limit_cs" ] || return 1
            fi
        else
            [ $(( _wait_loops * 20 )) -lt "$_wait_limit_cs" ] || return 1
        fi
        sleep 0.2
        _wait_loops=$(( _wait_loops + 1 ))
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
    if [ -z "$_ticks" ]; then
        log WARN jvm-kill SKIP "cannot read start time for pid=${_pid}"
        return
    fi
    _uptime=""
    { read -r _uptime _rest </proc/uptime; } 2>/dev/null
    _uptime_sec=$(uint_or_default "${_uptime%%.*}" "")
    if [ -z "$_uptime_sec" ]; then
        log WARN jvm-kill SKIP "cannot read /proc/uptime"
        return
    fi
    _clk_tck=$(uint_or_default "$(getconf CLK_TCK 2>/dev/null)" 100)
    [ "$_clk_tck" -gt 0 ] || _clk_tck=100
    _ticks_dec=$(uint_or_default "$_ticks" "")
    if [ -z "$_ticks_dec" ]; then
        log WARN jvm-kill SKIP "cannot parse start time for pid=${_pid}"
        return
    fi
    _age=$(( _uptime_sec - _ticks_dec / _clk_tck ))
    if [ "$_age" -lt 0 ]; then
        _age=0
    fi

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

    if ! is_same_jboss_jvm "$_pid" "$_ticks"; then
        log INFO jvm-kill SKIP "pid=${_pid} already exited before SIGTERM"
        return
    fi
    log_kill ERROR NG "sending SIGTERM to JBoss EAP JVM pid=${_pid} cause=${KILL_REASON}"
    # 待ちの起点は SIGTERM の送信時刻。スクリプト開始起点だと、チェック本体に
    # 時間がかかった回では猶予がほぼゼロになり、即 SIGKILL になってしまう。
    if kill -TERM "$_pid" 2>/dev/null; then
        if wait_jvm_exit "$_pid" "$_ticks" "$KILL_DEADLINE"; then
            # 通常は JVM の終了と同時にコンテナが止まり、ここより先は実行されない
            log_kill ERROR NG "JBoss EAP JVM terminated"
            return
        fi
    fi
    # バックエンドや EFS の応答待ちで正常停止が終わらない場合はここで強制終了する
    if is_same_jboss_jvm "$_pid" "$_ticks"; then
        log_kill ERROR NG "JVM still running; sending SIGKILL pid=${_pid}"
        if ! kill -KILL "$_pid" 2>/dev/null; then
            if is_same_jboss_jvm "$_pid" "$_ticks"; then
                log_kill ERROR NG "JVM pid=${_pid} could not be killed (no permission, or the JVM itself is PID 1)"
                return
            fi
        elif ! wait_jvm_exit "$_pid" "$_ticks" 1; then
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
