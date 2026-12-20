#!/bin/bash
# PowerDNS(ct-dns)に、LXCのAレコードを登録・削除する。
# RFC 2136(nsupdate)で、TSIG署名付きの動的更新を、権威サーバへ直接送る。
#
#   ./entry-dns.sh                 カレントの 10_terraform.auto.tfvars.json にある
#                                  <hostname>.<ip_domain> を、<ip_address> で登録する。
#                                  既に同じIPで登録されていれば削除する(トグル)。
#                                  別のIPで登録されていれば、新しいIPに置き換える。
#   ./entry-dns.sh <FQDN> <IP>     手動で登録する(既にあれば置き換える)
#   ./entry-dns.sh -d <FQDN>       手動で削除する
#   ./entry-dns.sh -c <FQDN>       登録内容を確認する(権威サーバへ直接問い合わせる)
#
# 例:
#   ./entry-dns.sh
#   ./entry-dns.sh ct-mail.example.local 10.0.2.4
#   ./entry-dns.sh -d ct-mail.example.local
#
# 前提:
#   - nsupdate と dig(Ubuntu/Debianは bind9-dnsutils)、pass が使えること。引数なしのときは jq も必要
#   - TSIG鍵(base64)がpassに入っていること(ct-dns の playbook と同じエントリ)
#   - このPCが、ct-dns の allow-dnsupdate-from(LAN)の中にあること
#   - 初回や、しばらく経ったあとは、先に 'pass show <エントリ> >/dev/null' でパスフレーズを入力しておく
#
# 設定は、環境変数で上書きできる(例: DNS_SERVER=10.0.2.7 ./entry-dns.sh)。
set -euo pipefail
umask 077

# --- 設定項目 ---
DNS_SERVER="${DNS_SERVER:-10.0.2.6}"             # ct-dns
DNS_PORT="${DNS_PORT:-5300}"                       # 権威サーバのポート(53番はRecursorなので使わない)
TSIG_NAME="${TSIG_NAME:-acme-update}"              # ゾーンに紐づけたTSIG鍵の名前
TSIG_ALGORITHM="${TSIG_ALGORITHM:-hmac-sha256}"
PASS_ENTRY="${PASS_ENTRY:-dns/tsig-acme-update}"   # TSIG鍵(base64)を入れたpassのエントリ
DEFAULT_TTL="${DEFAULT_TTL:-300}"
JSON_FILE="${JSON_FILE:-10_terraform.auto.tfvars.json}"
ZONE="${ZONE:-}"                                   # 省略すると、権威サーバのSOAから自動で判定する

KEYFILE=""
cleanup() {
    if [[ -n "$KEYFILE" ]]; then
        rm -f "$KEYFILE"
    fi
}
trap cleanup EXIT

die() {
    echo "エラー: $*" >&2
    exit 1
}

show_usage() {
    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
    exit 1
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "$1 が見つかりません($2)"
}

# --- 入力の検証(nsupdateへ渡す文字列を、安全なものに限る) ---
validate_fqdn() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "ホスト名の形式が正しくありません: $1"
}

validate_ip() {
    local ip="$1" octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "IPv4アドレスの形式が正しくありません: $ip"
    local IFS=.
    for octet in $ip; do
        (( 10#$octet <= 255 )) || die "IPv4アドレスの形式が正しくありません: $ip"
    done
}

# --- 権威サーバへの直接の問い合わせ(Recursorのキャッシュを通さない) ---
auth_dig() {
    dig +short +norec +time=3 +tries=1 -p "$DNS_PORT" "@${DNS_SERVER}" "$@" 2>/dev/null
}

# 権威サーバから見て、名前が属するゾーンを返す
find_zone() {
    local name="${1%.}" out
    if [[ -n "$ZONE" ]]; then
        echo "${ZONE%.}"
        return 0
    fi
    while [[ "$name" == *.* ]]; do
        name="${name#*.}"
        out="$(auth_dig SOA "$name")" || die "権威サーバ(${DNS_SERVER}:${DNS_PORT})に問い合わせできません"
        if [[ -n "$out" ]]; then
            echo "$name"
            return 0
        fi
    done
    return 1
}

# 登録されているAレコードのIPを、1行ずつ表示する
current_ips() {
    auth_dig A "${1%.}" || die "権威サーバ(${DNS_SERVER}:${DNS_PORT})に問い合わせできません"
}

# --- TSIG鍵ファイルの作成(一時ファイル。終了時に削除する) ---
make_keyfile() {
    [[ -z "$KEYFILE" ]] || return 0
    local secret
    if ! secret="$(pass show "$PASS_ENTRY" 2>/dev/null)"; then
        die "passのエントリ ${PASS_ENTRY} を読めません。先に 'pass show ${PASS_ENTRY} >/dev/null' を実行して、パスフレーズを入力してください"
    fi
    secret="$(printf '%s' "$secret" | head -n 1 | tr -d '[:space:]')"
    [[ "$secret" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || die "passのエントリ ${PASS_ENTRY} が、base64の鍵ではありません"
    KEYFILE="$(mktemp)"
    printf 'key "%s" {\n    algorithm %s;\n    secret "%s";\n};\n' \
        "$TSIG_NAME" "$TSIG_ALGORITHM" "$secret" >"$KEYFILE"
}

# nsupdateで、ゾーンへ更新を送る。引数: <ゾーン> <updateの行>...
nsupdate_run() {
    local zone="$1"
    shift
    make_keyfile
    {
        printf 'server %s %s\n' "$DNS_SERVER" "$DNS_PORT"
        printf 'zone %s\n' "$zone"
        printf '%s\n' "$@"
        printf 'send\n'
    } | nsupdate -k "$KEYFILE" \
        || die "nsupdateが失敗しました。TSIG鍵が ct-dns と一致しているか、このPCがLAN内にあるかを確認してください"
}

show_result() {
    local fqdn="${1%.}" out
    out="$(current_ips "$fqdn")"
    if [[ -n "$out" ]]; then
        echo "  ${fqdn} A: $(echo "$out" | tr '\n' ' ')"
    else
        echo "  ${fqdn}: Aレコードはありません"
    fi
}

# --- 登録処理(既にあれば置き換える) ---
execute_put() {
    local fqdn="${1%.}" ip="$2" zone
    validate_fqdn "$fqdn"
    validate_ip "$ip"
    zone="$(find_zone "$fqdn")" || die "${fqdn} が属するゾーンが、権威サーバ(${DNS_SERVER}:${DNS_PORT})に見つかりません"
    echo "Registering DNS record: ${fqdn} -> ${ip} (zone ${zone}, TTL ${DEFAULT_TTL})..."
    nsupdate_run "$zone" \
        "update delete ${fqdn}. A" \
        "update add ${fqdn}. ${DEFAULT_TTL} A ${ip}"
    show_result "$fqdn"
    echo "Done."
}

# --- 削除処理 ---
execute_delete() {
    local fqdn="${1%.}" zone
    validate_fqdn "$fqdn"
    zone="$(find_zone "$fqdn")" || die "${fqdn} が属するゾーンが、権威サーバ(${DNS_SERVER}:${DNS_PORT})に見つかりません"
    echo "Deleting DNS record for ${fqdn} (zone ${zone})..."
    nsupdate_run "$zone" "update delete ${fqdn}. A"
    show_result "$fqdn"
    echo "Done."
}

# ==========================================
# メイン処理の分岐
# ==========================================
need_cmd nsupdate "bind9-dnsutils をインストールしてください"
need_cmd dig "bind9-dnsutils をインストールしてください"
need_cmd pass "TSIG鍵の取得に必要です"

# --- パターンA: 引数なし(JSONファイルを元にトグル動作) ---
if [[ $# -eq 0 ]]; then
    need_cmd jq "sudo apt install jq でインストールしてください"
    [[ -f "$JSON_FILE" ]] || die "JSONファイル '${JSON_FILE}' が、カレントディレクトリにありません"

    echo "Reading configurations from ${JSON_FILE}..."
    HOSTNAME_VALUE="$(jq -r '.lxc_settings.hostname // empty' "$JSON_FILE")"
    IP_DOMAIN="$(jq -r '.lxc_settings.net.ip_domain // empty' "$JSON_FILE")"
    RAW_IP_ADDRESS="$(jq -r '.lxc_settings.net.ip_address // empty' "$JSON_FILE")"

    [[ -n "$HOSTNAME_VALUE" && -n "$IP_DOMAIN" && -n "$RAW_IP_ADDRESS" ]] \
        || die "JSONから、hostname / ip_domain / ip_address を読み取れませんでした"
    [[ "$RAW_IP_ADDRESS" != "dhcp" ]] || die "ip_address が dhcp のため、登録するIPが決まりません。手動で指定してください"

    IP_ADDRESS="${RAW_IP_ADDRESS%%/*}"          # /16 などのサフィックスを取り除く
    DOMAIN="${HOSTNAME_VALUE}.${IP_DOMAIN}"     # 例: ct-mail.example.local
    validate_fqdn "$DOMAIN"
    validate_ip "$IP_ADDRESS"

    EXISTING="$(current_ips "$DOMAIN")"
    if [[ -z "$EXISTING" ]]; then
        echo "Record [${DOMAIN}] does not exist."
        execute_put "$DOMAIN" "$IP_ADDRESS"
    elif [[ "$EXISTING" == "$IP_ADDRESS" ]]; then
        echo "Record [${DOMAIN}] already exists (${IP_ADDRESS})."
        execute_delete "$DOMAIN"
    else
        echo "Record [${DOMAIN}] exists with a different IP ($(echo "$EXISTING" | tr '\n' ' ')). Replacing it."
        execute_put "$DOMAIN" "$IP_ADDRESS"
    fi

# --- パターンB: 手動削除(第1引数が -d) ---
elif [[ "$1" == "-d" ]]; then
    [[ -n "${2:-}" ]] || show_usage
    execute_delete "$2"

# --- パターンC: 確認(第1引数が -c) ---
elif [[ "$1" == "-c" ]]; then
    [[ -n "${2:-}" ]] || show_usage
    validate_fqdn "${2%.}"
    show_result "$2"

# --- パターンD: 手動登録(引数が2つ) ---
elif [[ $# -eq 2 && "$1" != -* ]]; then
    execute_put "$1" "$2"

else
    show_usage
fi
