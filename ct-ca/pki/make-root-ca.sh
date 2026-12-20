#!/usr/bin/env bash
# ルートCAを作成する(最初に1回だけ実行)
#
#   ./make-root-ca.sh
#
# ルートCAの秘密鍵(ca/ca.key)は、CA用LXCには置かない。中間CAの署名にだけ使う。
# このリポジトリで管理する場合は、git-crypt で暗号化する対象にすること(.gitattributes を参照)。
#
# 設定の優先順位: 環境変数 > ../10_terraform.auto.tfvars.json > 既定値
#   CA_CN      CAの名前   (tfvars: service_settings.ca.pki.root.common_name / 既定: Private Root CA)
#   CA_O       組織名     (tfvars: service_settings.ca.pki.organization     / 既定: Private)
#   CA_DAYS    有効日数   (tfvars: service_settings.ca.pki.root.valid_days  / 既定: 3650)
#
# 秘密鍵のパスフレーズの取得元(上から優先。どれも無ければ、対話で入力する):
#   ROOT_KEY_PASSWORD_FILE  パスフレーズを書いたファイル(旧名 CA_PASSFILE も使える)
#   ROOT_KEY_PASS_ENTRY     passのエントリ名(tfvars: service_settings.ca.pki.pass.root_key)
#   長いパスフレーズを手入力せずに使えるよう、./gen-secrets.sh で先に生成しておくとよい
#   CA_NOPASS  1 にすると秘密鍵をパスフレーズなしにする(非推奨。テスト用)
#
# 出力: ./ca/ca.key (秘密鍵) と ./ca/ca.crt (各端末に配布する証明書)
set -euo pipefail
cd "$(dirname "$0")"

# shellcheck disable=SC1091
source ./secret-lib.sh

tfv() { python3 ./tfvars.py "$@"; }

CA_CN="${CA_CN:-$(tfv service_settings.ca.pki.root.common_name 'Private Root CA')}"
CA_O="${CA_O:-$(tfv service_settings.ca.pki.organization 'Private')}"
CA_DAYS="${CA_DAYS:-$(tfv service_settings.ca.pki.root.valid_days 3650)}"
CA_DIR="./ca"
ROOT_KEY_PASSWORD_FILE="${ROOT_KEY_PASSWORD_FILE:-${CA_PASSFILE:-}}"
ROOT_KEY_PASS_ENTRY="${ROOT_KEY_PASS_ENTRY:-$(tfv service_settings.ca.pki.pass.root_key)}"

if [[ -e "$CA_DIR/ca.key" || -e "$CA_DIR/ca.crt" ]]; then
    echo "既にルートCAが存在します: $CA_DIR (上書きしません)" >&2
    exit 1
fi

umask 077
WORK="$(secure_tmpdir)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$CA_DIR"

PASS_ARGS=()
if [[ "${CA_NOPASS:-0}" == "1" ]]; then
    openssl genrsa -out "$CA_DIR/ca.key" 4096
elif secret_load "$WORK/root.pw" "$ROOT_KEY_PASSWORD_FILE" "$ROOT_KEY_PASS_ENTRY"; then
    openssl genrsa -aes256 -passout "file:$WORK/root.pw" -out "$CA_DIR/ca.key" 4096
    PASS_ARGS=(-passin "file:$WORK/root.pw")
else
    echo "ルートCAの秘密鍵を保護するパスフレーズを入力してください(中間CAの署名時に必要です)"
    openssl genrsa -aes256 -out "$CA_DIR/ca.key" 4096
fi

# pathlen:1 ... この下に中間CAを1段だけ置ける(中間CAの下にはさらにCAを置けない)
openssl req -x509 -new -key "$CA_DIR/ca.key" "${PASS_ARGS[@]}" -sha256 -days "$CA_DAYS" \
    -subj "/O=${CA_O}/CN=${CA_CN}" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:1" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "subjectKeyIdentifier=hash" \
    -out "$CA_DIR/ca.crt"

chmod 600 "$CA_DIR/ca.key"
chmod 644 "$CA_DIR/ca.crt"

echo
echo "ルートCAを作成しました。"
echo "  名前: CN=${CA_CN} / O=${CA_O} / 有効期間: ${CA_DAYS}日"
echo "  各端末に配布する証明書: $CA_DIR/ca.crt"
echo "  秘密鍵(配布しない・CA用LXCに置かない・gitには git-crypt で暗号化して入れる): $CA_DIR/ca.key"
