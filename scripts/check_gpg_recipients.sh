#!/bin/bash
# gopass(pass) ストアの各 .gpg が、どの鍵向けに暗号化されているかを調べ、
# 10_repository.json の crypt_settings.gpg_id で指定した鍵「以外」の鍵向けに
# 暗号化されたエントリがあれば警告する。復号はしないのでパスフレーズは聞かれない。
# リポジトリのルート(10_repository.json のある場所)で実行すること。
#   使い方: ./check_gpg_recipients.sh [ストアのパス]
#   終了コード: 0=問題なし / 1=警告またはエラーあり
# ※ gpg_id は、暗号化用サブ鍵ID・主鍵ID・フィンガープリントのいずれでもよい。
#   メールアドレスなど複数の鍵に一致しうる指定はエラーにする。
set -euo pipefail

JSON_FILE="$(pwd)/10_repository.json"

# --- ストアの場所 ---
if [ -n "${1:-}" ]; then
    STORE="$1"
elif [ -n "${PASSWORD_STORE_DIR:-}" ]; then
    STORE="$PASSWORD_STORE_DIR"
elif command -v gopass.exe >/dev/null 2>&1; then
    STORE="$HOME/AppData/Local/gopass/stores/root"
else
    STORE="$HOME/.password-store"
fi

for cmd in gpg jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "エラー: '$cmd' が見つかりません。" >&2
        exit 1
    fi
done
if [ ! -f "$JSON_FILE" ]; then
    echo "エラー: 設定ファイル '$JSON_FILE' が存在しません。" >&2
    exit 1
fi
if [ ! -d "$STORE" ]; then
    echo "エラー: ストア '$STORE' が見つかりません。" >&2
    exit 1
fi

# --- gpg_id の取得(Windows版jqが出力しうるCRは除去する) ---
GPG_ID="$(jq -r '.crypt_settings.gpg_id' "$JSON_FILE" | tr -d '\r')"
if [ -z "$GPG_ID" ] || [ "$GPG_ID" = "null" ]; then
    echo "エラー: json から crypt_settings.gpg_id を取得できませんでした。" >&2
    exit 1
fi

# --- gpg_id を、その鍵(主鍵+全サブ鍵)のID一覧に展開する ---
KEYINFO="$(gpg --list-keys --with-colons "$GPG_ID" 2>/dev/null | tr -d '\r' || true)"
PUB_COUNT="$(printf '%s\n' "$KEYINFO" | grep -c '^pub:' || true)"

declare -A ALLOWED=()
if [ "$PUB_COUNT" -gt 1 ]; then
    echo "エラー: gpg_id '${GPG_ID}' が ${PUB_COUNT} 本の鍵に一致します。鍵IDまたはフィンガープリントで指定してください。" >&2
    exit 1
elif [ "$PUB_COUNT" -eq 1 ]; then
    while IFS= read -r id; do
        [ -n "$id" ] && ALLOWED["$id"]=1
    done < <(printf '%s\n' "$KEYINFO" | awk -F: '$1=="pub" || $1=="sub" {print toupper($5)}')
else
    norm="$(printf '%s' "$GPG_ID" | tr -d ' ' | sed 's/^0[xX]//' | tr 'a-f' 'A-F')"
    ALLOWED["${norm: -16}"]=1
    echo "警告: gpg_id '${GPG_ID}' の鍵がこのPCの鍵リングに見つかりません。IDの文字列一致のみで判定します。" >&2
fi
echo "指定鍵(gpg_id): ${GPG_ID}  → 一致する鍵ID: ${!ALLOWED[*]}"

# --- 鍵IDから uid を引く(結果は使い回す) ---
declare -A LABEL=()
key_label() {
    if [ -z "${LABEL[$1]+x}" ]; then
        local u
        u="$(gpg --list-keys --with-colons "$1" 2>/dev/null | tr -d '\r' | awk -F: '$1=="uid"{print $10; exit}' || true)"
        LABEL["$1"]="${u:-この鍵リングに無い鍵}"
    fi
    printf '%s' "${LABEL[$1]}"
}

total=0; clean=0; extra=0; missing=0; unknown=0

while IFS= read -r -d '' f; do
    total=$((total + 1))
    rel="${f#"$STORE"/}"

    mapfile -t ids < <(gpg --list-packets "$f" 2>/dev/null | tr -d '\r' \
        | sed -n 's/^:pubkey enc packet:.*keyid \([0-9A-Fa-f]\{16\}\).*/\1/p' \
        | tr 'a-f' 'A-F' | sort -u || true)

    if [ "${#ids[@]}" -eq 0 ]; then
        unknown=$((unknown + 1))
        echo "[警告: 宛先不明]   $rel   (公開鍵暗号の宛先を読み取れません)"
        continue
    fi

    has_allowed=0; others=()
    for id in "${ids[@]}"; do
        if [ -n "${ALLOWED[$id]+x}" ]; then
            has_allowed=1
        else
            others+=("$id")
        fi
    done

    if [ "$has_allowed" -eq 0 ]; then
        missing=$((missing + 1))
        echo "[警告: 指定鍵なし] $rel   (gpg_id の鍵では復号できません)"
    fi
    if [ "${#others[@]}" -gt 0 ]; then
        extra=$((extra + 1))
        echo "[警告: 他の鍵あり] $rel"
        for id in "${others[@]}"; do
            echo "                    - ${id}  $(key_label "$id")"
        done
    fi
    if [ "$has_allowed" -eq 1 ] && [ "${#others[@]}" -eq 0 ]; then
        clean=$((clean + 1))
    fi
done < <(find "$STORE" -name '*.gpg' -not -path '*/.git/*' -print0 | sort -z)

echo "-----"
echo "対象ファイル数                : $total"
echo "指定鍵のみ(問題なし)        : $clean"
echo "指定鍵以外の鍵も含む          : $extra"
echo "指定鍵が含まれない            : $missing"
echo "宛先を読み取れない            : $unknown"

if [ "$extra" -gt 0 ] || [ "$missing" -gt 0 ] || [ "$unknown" -gt 0 ]; then
    echo "警告: gpg_id 以外の鍵向けに暗号化されたエントリがあります。上記を確認してください。" >&2
    exit 1
fi
echo "OK: すべてのエントリが gpg_id の鍵のみで暗号化されています。"
