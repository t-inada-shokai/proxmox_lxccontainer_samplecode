#!/usr/bin/env bash
# 中間CAと、step-caの設定一式(デプロイ用バンドル)を作る
#
#   ./init-ca-bundle.sh [オプション]
#
# 値は、オプション > ../10_terraform.auto.tfvars.json > 既定値 の順で決まる。
# tfvars に書いておけば、オプションなしで実行できる(--dns も不要)。
#
# オプション:
#   --dns <名前>       CAのHTTPS証明書に入れるIP/ホスト名(複数指定可。127.0.0.1とlocalhostは自動で入る)
#                      省略時は tfvars から作る: lxc_settings.net.ip_address のIP、
#                      <hostname>.<ip_domain>、service_settings.ca.extra_dns_names
#   --name <名前>      組織名(tfvars: service_settings.ca.pki.organization / 既定: Private)
#                      中間CAの名前は「<名前> Intermediate CA」になる
#   --address <addr>   コンテナ内の待受(既定: :9000)
#   --provisioner <名> JWKプロビジョナの名前(tfvars: service_settings.ca.pki.provisioner / 既定: admin)
#   --default-dur <期間> 証明書の既定の有効期間(tfvars: ...pki.default_duration / 既定: 2160h = 90日)
#   --max-dur <期間>     証明書の最大の有効期間(tfvars: ...pki.max_duration / 既定: 17520h = 730日)
#
# パスワードの取得元(上から優先。どれも無ければ、対話で入力する):
#   ルートCAの秘密鍵のパスフレーズ
#     ROOT_KEY_PASSWORD_FILE  パスフレーズを書いたファイル
#     ROOT_KEY_PASS_ENTRY     passのエントリ名(tfvars: service_settings.ca.pki.pass.root_key)
#   プロビジョナ(証明書の発行用)のパスワード
#     PROVISIONER_PASSWORD_FILE  パスワードを書いたファイル
#     PROVISIONER_PASS_ENTRY     passのエントリ名(tfvars: service_settings.ca.pki.pass.provisioner)
#   どちらも ./gen-secrets.sh で先に生成しておくとよい
#
# 出力:
#   ./bundle/   CA用LXCに配置するファイル一式(ルートCAの秘密鍵は含まれない)
#   ./admin/provisioner-password  証明書の発行(APIの呼び出し)に使うパスワード。端末側に保管する
#               (プロビジョナのパスワードを pass から取得した場合は作らない。issue-cert.sh が pass から読む)
#
# 前提: step CLI、openssl、python3 が使えること
set -euo pipefail
cd "$(dirname "$0")"

# shellcheck disable=SC1091
source ./secret-lib.sh

tfv() { python3 ./tfvars.py "$@"; }

ROOT_KEY_PASS_ENTRY="${ROOT_KEY_PASS_ENTRY:-$(tfv service_settings.ca.pki.pass.root_key)}"
PROVISIONER_PASS_ENTRY="${PROVISIONER_PASS_ENTRY:-$(tfv service_settings.ca.pki.pass.provisioner)}"
NAME="$(tfv service_settings.ca.pki.organization Private)"
ADDRESS=":9000"
PROVISIONER="$(tfv service_settings.ca.pki.provisioner admin)"
DEFAULT_DUR="$(tfv service_settings.ca.pki.default_duration 2160h)"
MAX_DUR="$(tfv service_settings.ca.pki.max_duration 17520h)"
DNS=()

die() {
    echo "エラー: $*" >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dns) DNS+=("$2"); shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --address) ADDRESS="$2"; shift 2 ;;
        --provisioner) PROVISIONER="$2"; shift 2 ;;
        --default-dur) DEFAULT_DUR="$2"; shift 2 ;;
        --max-dur) MAX_DUR="$2"; shift 2 ;;
        -h | --help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        *) die "不明なオプション: $1" ;;
    esac
done

# --dns が無ければ、tfvars から作る(LXCのIP、FQDN、追加分)
if [[ ${#DNS[@]} -eq 0 ]]; then
    ip_cidr="$(tfv lxc_settings.net.ip_address)"
    if [[ -n "$ip_cidr" && "$ip_cidr" != "dhcp" ]]; then
        DNS+=("${ip_cidr%%/*}")
    fi
    host="$(tfv lxc_settings.hostname)"
    domain="$(tfv lxc_settings.net.ip_domain)"
    if [[ -n "$host" && -n "$domain" ]]; then
        DNS+=("${host}.${domain}")
    fi
    while IFS= read -r extra; do
        [[ -n "$extra" ]] && DNS+=("$extra")
    done < <(tfv service_settings.ca.extra_dns_names)
fi
[[ ${#DNS[@]} -ge 1 ]] || die "--dns を指定するか、tfvars(lxc_settings)を用意してください"
command -v step >/dev/null || die "step CLI が見つかりません"
command -v openssl >/dev/null || die "openssl が見つかりません"
[[ -f ca/ca.crt && -f ca/ca.key ]] || die "ルートCAがありません。先に ./make-root-ca.sh を実行してください"
[[ ! -e bundle ]] || die "bundle/ が既に存在します(上書きしません)。作り直す場合は削除してください"

# ルートCAが中間CAを署名できること(pathlen)を確認する
if ! openssl x509 -in ca/ca.crt -noout -ext basicConstraints | grep -q 'pathlen:[1-9]'; then
    die "このルートCAは中間CAを置けません(pathlen:1以上が必要)。./make-root-ca.sh で作り直してください"
fi

umask 077
WORK="$(secure_tmpdir)"
trap 'rm -rf "$WORK"' EXIT

# --- パスワード類 -------------------------------------------------------------
ROOT_PW_ARGS=()
if grep -q "ENCRYPTED" ca/ca.key; then
    if ! secret_load "$WORK/root.pw" "${ROOT_KEY_PASSWORD_FILE:-}" "$ROOT_KEY_PASS_ENTRY"; then
        read -rsp "ルートCAの秘密鍵のパスフレーズ: " rootpw
        echo
        printf '%s' "$rootpw" >"$WORK/root.pw"
    fi
    ROOT_PW_ARGS=(--key-password-file "$WORK/root.pw")
fi

# 中間CAの秘密鍵のパスワード(CA用LXCの secrets/password に置き、無人で起動できるようにする)
openssl rand -base64 36 | tr -d '\n' >"$WORK/int.pw"

# プロビジョナのパスワード(証明書を発行するときに必要。CA用LXCには置かない)
PROV_FROM_PASS=0
if secret_load "$WORK/prov.pw" "${PROVISIONER_PASSWORD_FILE:-}" "$PROVISIONER_PASS_ENTRY"; then
    [[ -n "${PROVISIONER_PASSWORD_FILE:-}" ]] || PROV_FROM_PASS=1
else
    read -rsp "プロビジョナ(証明書の発行用)のパスワードを決めて入力: " p1
    echo
    read -rsp "もう一度入力: " p2
    echo
    [[ "$p1" == "$p2" ]] || die "パスワードが一致しません"
    printf '%s' "$p1" >"$WORK/prov.pw"
fi

# --- step ca init(既存のルートから中間CAを作る) -------------------------------------
export STEPPATH="$WORK/step"
# 127.0.0.1 / localhost を先頭に入れる(コンテナ内の step ca health が defaults.json の ca-url で接続するため)
DNS_ARGS=(--dns 127.0.0.1 --dns localhost)
for d in "${DNS[@]}"; do DNS_ARGS+=(--dns "$d"); done

step ca init --deployment-type=standalone \
    --name "$NAME" "${DNS_ARGS[@]}" --address "$ADDRESS" \
    --provisioner "$PROVISIONER" --acme \
    --password-file "$WORK/int.pw" \
    --provisioner-password-file "$WORK/prov.pw" \
    --root ca/ca.crt --key ca/ca.key "${ROOT_PW_ARGS[@]}"

# --- ca.json のパスをコンテナ内(/home/step)に直し、有効期間を設定する -----------------------
sed -i "s#${STEPPATH}#/home/step#g" "$STEPPATH/config/ca.json" "$STEPPATH/config/defaults.json"

python3 - "$STEPPATH/config/ca.json" "$DEFAULT_DUR" "$MAX_DUR" <<'PY'
import json
import sys

path, default_dur, max_dur = sys.argv[1:4]
with open(path) as f:
    conf = json.load(f)
for prov in conf["authority"]["provisioners"]:
    claims = prov.setdefault("claims", {})
    claims["defaultTLSCertDuration"] = default_dur
    claims["maxTLSCertDuration"] = max_dur
with open(path, "w") as f:
    json.dump(conf, f, indent=4)
    f.write("\n")
PY

# --- デプロイ用バンドルを作る(ルートCAの秘密鍵は含めない) -------------------------------
mkdir -p bundle/certs bundle/secrets bundle/config
cp "$STEPPATH/certs/root_ca.crt" "$STEPPATH/certs/intermediate_ca.crt" bundle/certs/
cp "$STEPPATH/secrets/intermediate_ca_key" bundle/secrets/
cp "$WORK/int.pw" bundle/secrets/password
cp "$STEPPATH/config/ca.json" "$STEPPATH/config/defaults.json" bundle/config/
chmod 600 bundle/secrets/*
if [[ $PROV_FROM_PASS -eq 1 ]]; then
    PROV_NOTE="パスワードは pass:${PROVISIONER_PASS_ENTRY} (admin/ には作りません)"
else
    mkdir -p admin
    cp "$WORK/prov.pw" admin/provisioner-password
    chmod 600 admin/provisioner-password
    PROV_NOTE="パスワードは ./admin/provisioner-password"
fi

FP="$(step certificate fingerprint ca/ca.crt)"
echo
echo "バンドルを作成しました: ./bundle/"
echo "  CAの名前に入れた値: ${DNS[*]}"
echo "  ルートCAの秘密鍵は含まれていません(確認: ls -R bundle/secrets)"
echo "  ルートCAのフィンガープリント: $FP"
echo "  プロビジョナ名: $PROVISIONER ($PROV_NOTE)"
