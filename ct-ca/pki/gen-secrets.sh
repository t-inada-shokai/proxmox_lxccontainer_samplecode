#!/usr/bin/env bash
# ルートCAの秘密鍵のパスフレーズと、プロビジョナのパスワードを、ランダムに生成して保存する
#
#   ./gen-secrets.sh [--length <文字数>] [--files <ディレクトリ>]
#
# 保存先:
#   既定           pass(Debianの password-store)。エントリ名は tfvars の
#                    service_settings.ca.pki.pass.root_key(ルートCAのパスフレーズ)
#                    service_settings.ca.pki.pass.provisioner(プロビジョナのパスワード)
#                  環境変数 ROOT_KEY_PASS_ENTRY / PROVISIONER_PASS_ENTRY でも指定できる
#   --files <dir>  pass を使わず、<dir>/root-key-passphrase と <dir>/provisioner-password に保存する
#                  (<dir> はリポジトリの外、または git-crypt の暗号化対象にすること)
#
# 文字数の既定は64(英数字。約380ビット)。最低20。
# 既にあるものは上書きしない(中身も表示しない)。生成した値は画面に表示しない。
#
# 前提: python3(乱数の生成に secrets モジュールを使う)。pass を使う場合は pass と GPG鍵(pass init 済み)
set -euo pipefail
cd "$(dirname "$0")"

tfv() { python3 ./tfvars.py "$@"; }
die() {
    echo "エラー: $*" >&2
    exit 1
}

LENGTH=64
FILES_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --length) LENGTH="$2"; shift 2 ;;
        --files) FILES_DIR="$2"; shift 2 ;;
        -h | --help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        *) die "不明なオプション: $1" ;;
    esac
done
[[ "$LENGTH" =~ ^[0-9]+$ && "$LENGTH" -ge 20 ]] || die "--length は20以上の整数にしてください"

ROOT_KEY_PASS_ENTRY="${ROOT_KEY_PASS_ENTRY:-$(tfv service_settings.ca.pki.pass.root_key)}"
PROVISIONER_PASS_ENTRY="${PROVISIONER_PASS_ENTRY:-$(tfv service_settings.ca.pki.pass.provisioner)}"

# 英数字だけのランダムな文字列を出力する(記号を除くのは、どの場面でも引用符の問題を起こさないため)
generate() {
    python3 -c 'import secrets, string, sys
chars = string.ascii_letters + string.digits
print("".join(secrets.choice(chars) for _ in range(int(sys.argv[1]))))' "$1"
}

umask 077

if [[ -n "$FILES_DIR" ]]; then
    mkdir -p "$FILES_DIR"
    for name in root-key-passphrase provisioner-password; do
        if [[ -e "$FILES_DIR/$name" ]]; then
            echo "既にあります(そのまま): $FILES_DIR/$name"
        else
            generate "$LENGTH" >"$FILES_DIR/$name"
            chmod 600 "$FILES_DIR/$name"
            echo "作成しました: $FILES_DIR/$name"
        fi
    done
    echo
    echo "使い方(環境変数で渡す):"
    echo "  ROOT_KEY_PASSWORD_FILE=$FILES_DIR/root-key-passphrase ./make-root-ca.sh"
    echo "  ROOT_KEY_PASSWORD_FILE=$FILES_DIR/root-key-passphrase PROVISIONER_PASSWORD_FILE=$FILES_DIR/provisioner-password ./init-ca-bundle.sh"
    exit 0
fi

command -v pass >/dev/null || die "pass が見つかりません(--files <dir> ならファイルに保存できます)"
[[ -n "$ROOT_KEY_PASS_ENTRY" && -n "$PROVISIONER_PASS_ENTRY" ]] ||
    die "pass のエントリ名が未設定です。tfvars の service_settings.ca.pki.pass.root_key と .provisioner を設定してください"
[[ "$ROOT_KEY_PASS_ENTRY" != "$PROVISIONER_PASS_ENTRY" ]] || die "2つのエントリ名が同じです"

STORE="${PASSWORD_STORE_DIR:-$HOME/.password-store}"
[[ -f "$STORE/.gpg-id" ]] || die "pass が初期化されていません($STORE/.gpg-id がありません)。pass init <GPG鍵のID> を実行してください"

for entry in "$ROOT_KEY_PASS_ENTRY" "$PROVISIONER_PASS_ENTRY"; do
    if [[ -f "$STORE/$entry.gpg" ]]; then
        echo "既にあります(そのまま): pass:$entry"
    else
        generate "$LENGTH" | pass insert -m "$entry" >/dev/null
        echo "作成しました: pass:$entry"
    fi
done
echo
echo "確認(値が表示される): pass show $ROOT_KEY_PASS_ENTRY"
echo "passのストアと、そのGPG鍵は、必ずバックアップすること(失うと ca.key が使えなくなる)"
