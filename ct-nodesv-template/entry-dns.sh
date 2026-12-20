#!/bin/bash
# PowerDNS(ct-dns)に、LXCのAレコードを登録・削除する。
# RFC 2136(nsupdate)で、TSIG署名付きの動的更新を、権威サーバへ直接送る。
#
#   ./entry-dns.sh                 ヘルプを表示する。あわせて、カレントの 10_terraform.auto.tfvars.json
#                                  から読み取った「登録しようとする内容」を表示する(何も変更しない)。
#   ./entry-dns.sh -a              上のJSONの <hostname>.<ip_domain> を、<ip_address> で登録する。
#                                  既に別のIPで登録されていれば、新しいIPに置き換える。
#   ./entry-dns.sh -a <FQDN> <IP>  手動で登録する(既にあれば置き換える)
#   ./entry-dns.sh -d              上のJSONの <hostname>.<ip_domain> を削除する
#   ./entry-dns.sh -d <FQDN>       手動で削除する
#   ./entry-dns.sh -c [<FQDN>]     登録内容を確認する(権威サーバへ直接問い合わせる。FQDN省略時はJSONの名前)
#
# 例:
#   ./entry-dns.sh
#   ./entry-dns.sh -a
#   ./entry-dns.sh -a ct-mail.example.local 10.0.2.4
#   ./entry-dns.sh -d ct-mail.example.local
#
# 前提:
#   - nsupdate と dig(Ubuntu/Debianは bind9-dnsutils)、pass が使えること(-c は dig のみ)。JSONを読むときは jq も必要
#   - TSIG鍵(base64)がpassに入っていること(ct-dns の playbook と同じエントリ)
#   - このPCが、ct-dns の allow-dnsupdate-from(LAN)の中にあること
#   - 初回や、しばらく経ったあとは、先に 'pass show <エントリ> >/dev/null' でパスフレーズを入力しておく
#
# 設定は、環境変数で上書きできる(例: DNS_SERVER=10.0.2.7 ./entry-dns.sh -a)。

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

print_usage() {
    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
}

show_usage() {
    print_usage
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

# --- カレントのJSONから、登録対象を読み取る(失敗時は JSON_ERR に理由を入れて return 1) ---
#   成功時: DOMAIN=<hostname>.<ip_domain> / IP_ADDRESS=<ip_address の /n を除いたもの>
#   IP_ADDRESS は、未設定や dhcp のとき空になる(削除・確認には不要なので、ここでは失敗にしない)
DOMAIN=""; IP_ADDRESS=""; JSON_ERR=""
read_json_target() {
    local h d raw
    DOMAIN=""; IP_ADDRESS=""; JSON_ERR=""
    command -v jq >/dev/null 2>&1 || { JSON_ERR="jq が見つかりません(sudo apt install jq)"; return 1; }
    [[ -f "$JSON_FILE" ]] || { JSON_ERR="JSONファイル '${JSON_FILE}' が、カレントディレクトリにありません"; return 1; }
    h="$(jq -r '.lxc_settings.hostname // empty' "$JSON_FILE" 2>/dev/null)" || { JSON_ERR="JSONを解析できません: ${JSON_FILE}"; return 1; }
    d="$(jq -r '.lxc_settings.net.ip_domain // empty' "$JSON_FILE" 2>/dev/null)" || { JSON_ERR="JSONを解析できません: ${JSON_FILE}"; return 1; }
    raw="$(jq -r '.lxc_settings.net.ip_address // empty' "$JSON_FILE" 2>/dev/null)" || { JSON_ERR="JSONを解析できません: ${JSON_FILE}"; return 1; }
    [[ -n "$h" && -n "$d" ]] || { JSON_ERR="JSONから hostname / ip_domain を読み取れませんでした(ip_domain が未設定だと、FQDNが決まりません)"; return 1; }
    DOMAIN="${h}.${d}"
    if [[ -n "$raw" && "$raw" != "dhcp" ]]; then
        IP_ADDRESS="${raw%%/*}"          # /16 などのサフィックスを取り除く
    fi
    return 0
}

# 引数なしのとき: JSONから読み取れた内容を、実行内容として説明する(何も変更しない)
describe_json() {
    echo "== このディレクトリの設定(${JSON_FILE})から読み取った内容 =="
    if ! read_json_target; then
        echo "  読み取れませんでした: ${JSON_ERR}"
        return 0
    fi
    if [[ -n "$IP_ADDRESS" ]]; then
        echo "  ${DOMAIN} を ${IP_ADDRESS} で DNS(${DNS_SERVER}:${DNS_PORT})に登録します。"
        echo "  実行するには:  $0 -a"
    else
        echo "  ${DOMAIN} の登録に使うIPアドレスを、JSONから決められません(未設定または dhcp)。"
        echo "  手動で指定するには:  $0 -a ${DOMAIN} <IP>"
    fi
    echo "  削除するには:  $0 -d"
}

# --- 登録処理(既にあれば置き換える。同じIPで登録済みなら何もしない) ---
execute_put() {
    local fqdn="${1%.}" ip="$2" zone cur
    validate_fqdn "$fqdn"
    validate_ip "$ip"
    zone="$(find_zone "$fqdn")" || die "${fqdn} が属するゾーンが、権威サーバ(${DNS_SERVER}:${DNS_PORT})に見つかりません"
    cur="$(current_ips "$fqdn")"
    if [[ "$cur" == "$ip" ]]; then
        echo "既に登録されています(変更なし): ${fqdn} -> ${ip}"
        return 0
    fi
    if [[ -n "$cur" ]]; then
        echo "${fqdn} は別のIP($(echo "$cur" | tr '\n' ' '))で登録されています。置き換えます。"
    fi
    echo "${fqdn} を ${ip} で DNS に登録します(zone ${zone}, TTL ${DEFAULT_TTL})..."
    nsupdate_run "$zone" \
        "update delete ${fqdn}. A" \
        "update add ${fqdn}. ${DEFAULT_TTL} A ${ip}"
    show_result "$fqdn"
    echo "完了しました。"
}

# --- 削除処理 ---
execute_delete() {
    local fqdn="${1%.}" zone
    validate_fqdn "$fqdn"
    zone="$(find_zone "$fqdn")" || die "${fqdn} が属するゾーンが、権威サーバ(${DNS_SERVER}:${DNS_PORT})に見つかりません"
    echo "${fqdn} の A レコードを DNS から削除します(zone ${zone})..."
    nsupdate_run "$zone" "update delete ${fqdn}. A"
    show_result "$fqdn"
    echo "完了しました。"
}

# ==========================================
# メイン処理の分岐
# ==========================================
require_query_tools()  { need_cmd dig "bind9-dnsutils をインストールしてください"; }
require_update_tools() {
    require_query_tools
    need_cmd nsupdate "bind9-dnsutils をインストールしてください"
    need_cmd pass "TSIG鍵の取得に必要です"
}

case "${1:-}" in
    "")
        # 引数なし: ヘルプと、実行しようとする内容の説明だけ(何も変更しない)
        print_usage
        echo
        describe_json
        ;;

    -h|--help)
        print_usage
        ;;

    -a)
        require_update_tools
        if [[ $# -eq 1 ]]; then
            read_json_target || die "$JSON_ERR"
            [[ -n "$IP_ADDRESS" ]] || die "ip_address が未設定または dhcp のため、登録するIPが決まりません。手動で指定してください: $0 -a ${DOMAIN} <IP>"
            execute_put "$DOMAIN" "$IP_ADDRESS"
        elif [[ $# -eq 3 ]]; then
            execute_put "$2" "$3"
        else
            show_usage
        fi
        ;;

    -d)
        require_update_tools
        if [[ $# -eq 1 ]]; then
            read_json_target || die "$JSON_ERR"
            execute_delete "$DOMAIN"
        elif [[ $# -eq 2 ]]; then
            execute_delete "$2"
        else
            show_usage
        fi
        ;;

    -c)
        require_query_tools
        if [[ $# -eq 1 ]]; then
            read_json_target || die "$JSON_ERR"
            show_result "$DOMAIN"
        elif [[ $# -eq 2 ]]; then
            validate_fqdn "${2%.}"
            show_result "$2"
        else
            show_usage
        fi
        ;;

    *)
        show_usage
        ;;
esac
