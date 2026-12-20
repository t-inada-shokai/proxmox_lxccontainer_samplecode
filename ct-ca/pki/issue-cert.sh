#!/usr/bin/env bash
# CAのAPI(step-ca)でサーバ証明書を発行する
#
#   ./issue-cert.sh <名前> <SAN> [<SAN> ...]
#   ./issue-cert.sh --from-tfvars
#
#   例: ./issue-cert.sh mail-lxc IP:10.0.2.9 DNS:mail.example.local
#
# SANは「IP:」「DNS:」を付けても、付けなくてもよい。クライアントが接続に使うIP/ホスト名を、すべて入れること。
# 発行できるのは、CAの発行ポリシー(tfvars の service_settings.ca.policy)に合う名前だけ。
#
# --from-tfvars: ../10_terraform.auto.tfvars.json の service_settings.ca.pki.issue に書いた
#   証明書を、まとめて発行する(発行済みのものは飛ばす)。書き方:
#     "issue": [ { "name": "mail-lxc", "sans": ["IP:10.0.2.9", "DNS:mail.example.local"] } ]
#
# 設定(環境変数 > ./ca.env > ../10_terraform.auto.tfvars.json > 既定値):
#   STEP_CA_URL                      CAのURL(tfvars の lxc_settings.net.ip_address から https://<IP> を作る)
#   STEP_ROOT                        ルートCA証明書(既定: ./ca/ca.crt)
#   STEP_PROVISIONER                 プロビジョナ名(tfvars: service_settings.ca.pki.provisioner / 既定: admin)
#   プロビジョナのパスワード(上から優先):
#     STEP_PROVISIONER_PASSWORD_FILE(または PROVISIONER_PASSWORD_FILE)  パスワードを書いたファイル
#     PROVISIONER_PASS_ENTRY(tfvars: service_settings.ca.pki.pass.provisioner)  passのエントリ名
#     ./admin/provisioner-password
#   CERT_DURATION                    有効期間(tfvars: service_settings.ca.pki.default_duration / 既定: 2160h = 90日)
#   CERT_KTY                         鍵の種類 RSA/EC(既定: RSA。互換性のためRSA 2048)
#
# 出力: ./issued/<名前>/<名前>.key / <名前>.crt (リーフ) / <名前>-fullchain.crt (リーフ+中間CA)
#   サーバには、<名前>-fullchain.crt と <名前>.key を設定する(中間CAを含めて渡す必要がある)
set -euo pipefail
cd "$(dirname "$0")"
umask 077

# shellcheck disable=SC1091
source ./secret-lib.sh

tfv() { python3 ./tfvars.py "$@"; }
die() {
    echo "エラー: $*" >&2
    exit 1
}

# shellcheck disable=SC1091
[[ -f ./ca.env ]] && source ./ca.env

if [[ $# -lt 1 ]]; then
    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
    exit 1
fi
command -v step >/dev/null || die "step CLI が見つかりません"

# --- 設定 ---------------------------------------------------------------------
if [[ -z "${STEP_CA_URL:-}" ]]; then
    ip_cidr="$(tfv lxc_settings.net.ip_address)"
    if [[ -n "$ip_cidr" && "$ip_cidr" != "dhcp" ]]; then
        STEP_CA_URL="https://${ip_cidr%%/*}"
    fi
fi
[[ -n "${STEP_CA_URL:-}" ]] || die "STEP_CA_URL を設定してください(例: https://10.0.2.4)"
STEP_ROOT="${STEP_ROOT:-./ca/ca.crt}"
STEP_PROVISIONER="${STEP_PROVISIONER:-$(tfv service_settings.ca.pki.provisioner admin)}"
PROVISIONER_PASS_ENTRY="${PROVISIONER_PASS_ENTRY:-$(tfv service_settings.ca.pki.pass.provisioner)}"
CERT_DURATION="${CERT_DURATION:-$(tfv service_settings.ca.pki.default_duration 2160h)}"
CERT_KTY="${CERT_KTY:-RSA}"

[[ -f "$STEP_ROOT" ]] || die "ルートCA証明書がありません: $STEP_ROOT"

# プロビジョナのパスワードを、pass や指定のファイルから取る場合は、RAM上の一時ファイルに置く(終了時に削除)
WORK="$(secure_tmpdir)"
trap 'rm -rf "$WORK"' EXIT
if secret_load "$WORK/prov.pw" "${STEP_PROVISIONER_PASSWORD_FILE:-${PROVISIONER_PASSWORD_FILE:-}}" "$PROVISIONER_PASS_ENTRY"; then
    STEP_PROVISIONER_PASSWORD_FILE="$WORK/prov.pw"
else
    STEP_PROVISIONER_PASSWORD_FILE="./admin/provisioner-password"
    [[ -f "$STEP_PROVISIONER_PASSWORD_FILE" ]] || die "プロビジョナのパスワードがありません(./admin/provisioner-password も、pass の指定もありません)"
fi

# --- 1件を発行する: issue_one <名前> <SAN>... ------------------------------------------
issue_one() {
    local name="$1"
    shift
    local out="./issued/${name}"
    [[ ! -e "$out/${name}.crt" ]] || die "既に発行済みです: $out/${name}.crt (再発行するにはディレクトリを削除してください)"

    local san_args=() first="" value san
    for san in "$@"; do
        value="${san#IP:}"
        value="${value#DNS:}"
        [[ -n "$first" ]] || first="$value"
        san_args+=(--san "$value")
    done

    mkdir -p "$out"

    local key_args=(--kty "$CERT_KTY")
    [[ "$CERT_KTY" == "RSA" ]] && key_args+=(--size 2048)

    if ! step ca certificate "$first" "$out/${name}.bundle.crt" "$out/${name}.key" \
        --ca-url "$STEP_CA_URL" --root "$STEP_ROOT" \
        --provisioner "$STEP_PROVISIONER" --provisioner-password-file "$STEP_PROVISIONER_PASSWORD_FILE" \
        --not-after "$CERT_DURATION" "${key_args[@]}" "${san_args[@]}"; then
        rmdir "$out" 2>/dev/null || true # 失敗したときに空のディレクトリを残さない
        die "発行に失敗しました(${name})。発行ポリシー(tfvars の service_settings.ca.policy)と SAN を確認してください"
    fi

    # リーフ証明書だけのファイルと、リーフ+中間CAのファイルに整える
    openssl x509 -in "$out/${name}.bundle.crt" -out "$out/${name}.crt"
    mv "$out/${name}.bundle.crt" "$out/${name}-fullchain.crt"
    chmod 600 "$out/${name}.key"
    chmod 644 "$out/${name}.crt" "$out/${name}-fullchain.crt"

    echo
    echo "発行しました: $out/"
    echo "  秘密鍵    : ${name}.key"
    echo "  フルチェーン: ${name}-fullchain.crt (サーバに設定する。リーフ + 中間CA)"
    echo "  リーフのみ : ${name}.crt"
    openssl x509 -in "$out/${name}.crt" -noout -subject -dates -ext subjectAltName
}

umask 077

if [[ "$1" == "--from-tfvars" ]]; then
    count=0
    while IFS=$'\t' read -r name sans_line; do
        [[ -n "$name" ]] || continue
        if [[ -e "./issued/${name}/${name}.crt" ]]; then
            echo "飛ばします(発行済み): ${name}"
            continue
        fi
        IFS=$'\t' read -r -a sans <<<"$sans_line"
        issue_one "$name" "${sans[@]}"
        count=$((count + 1))
    done < <(python3 ./tfvars.py --issue-list)
    echo
    echo "tfvars からの発行: ${count}件"
else
    [[ $# -ge 2 ]] || die "SANを1つ以上指定してください"
    name="$1"
    shift
    issue_one "$name" "$@"
fi
