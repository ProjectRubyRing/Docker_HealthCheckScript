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
#   - 正常: exit 0 / 異常: exit 1
# ============================================================================

# ---- 定数 ------------------------------------------------------------------
SPECIAL_SERVICES="intraweb interapi sfapi"  # 帳票EFSチェックを要する特殊サービス名(ハイフン有無は無視して比較)
FRONT_COMPONENT="front"         # フロントを表すコンポーネント名(完全一致)
JBOSS_URL="http://localhost:18080/eap"
CURL_CONNECT_TIMEOUT=3          # 接続確立タイムアウト(秒)
CURL_MAX_TIME=5                 # リクエスト全体タイムアウト(秒)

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
check_dir_read() {
    _path=$1
    _check=$2

    if [ -z "$_path" ]; then
        log ERROR "$_check" NG "mount path variable is empty"
        return 1
    fi
    if [ ! -e "$_path" ]; then
        log ERROR "$_check" NG "path does not exist"
        return 1
    fi
    if [ ! -d "$_path" ]; then
        log ERROR "$_check" NG "path is not a directory"
        return 1
    fi
    if [ ! -r "$_path" ]; then
        log ERROR "$_check" NG "path is not readable (permission attribute)"
        return 1
    fi
    # 実際のディレクトリエントリ読み取り。パーミッション属性だけでなく
    # 実 I/O を検証する。出力は破棄しファイル名等はログに残さない。
    if ls -a -- "$_path" >/dev/null 2>&1; then
        log INFO "$_check" OK "directory read succeeded"
        return 0
    fi
    log ERROR "$_check" NG "directory read failed (permission/IO/mount error)"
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

# ============================================================================
# メイン処理
# ============================================================================

# 1) 必須環境変数
check_required_env || OVERALL=1

# 2) ログ用EFS読み取り(適用対象の全コンテナで必ず実施)
check_dir_read "${LOG_EFS_MOUNT_PATH:-}" log-efs || OVERALL=1

# 3) 帳票用EFS読み取り(SERVICE_NAME が特殊サービス かつ COMPORMENT_NAME=front のみ)
if is_special_service && \
   [ "${COMPORMENT_NAME:-}" = "$FRONT_COMPONENT" ]; then
    check_dir_read "${REPORT_EFS_MOUNT_PATH:-}" report-efs || OVERALL=1
else
    log INFO report-efs SKIP "not one of (${SPECIAL_SERVICES})/${FRONT_COMPONENT}"
fi

# 4) JBoss EAP HTTP 疎通(COMPORMENT_NAME=front のみ)
if [ "${COMPORMENT_NAME:-}" = "$FRONT_COMPONENT" ]; then
    check_jboss_http "$JBOSS_URL" || OVERALL=1
else
    log INFO jboss-http SKIP "component is not ${FRONT_COMPONENT}"
fi

# ---- 総合結果 --------------------------------------------------------------
if [ "$OVERALL" -eq 0 ]; then
    log INFO overall OK "all applicable checks passed"
    printf 'HEALTHCHECK OK\n'
    exit 0
fi

log ERROR overall NG "one or more applicable checks failed"
printf 'HEALTHCHECK NG\n'
exit 1
