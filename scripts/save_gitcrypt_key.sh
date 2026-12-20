#!/bin/bash
# git-crypt のキーを pass / gopass と連携・同期する。
# Linux / Windows(Git Bash) 共用。リポジトリのルートで実行すること。
#   使い方: ./save_gitcrypt_key.sh
set -euo pipefail

# git-gui から起動した Git Bash は GIT_DIR / GIT_WORK_TREE を設定している。
# これが残っていると、gopass が行うストア(別のリポジトリ)のgit操作が、
# 今いるリポジトリを見てしまい失敗する。解除しても、カレントのリポジトリは自動検出される。
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

JSON_FILE="$(pwd)/10_repository.json"

err() {
    echo "エラー: $*" >&2
    exit 1
}

# --- pass / gopass の切り替え ---
MODE=""
STORE_DIR=""
if command -v pass >/dev/null 2>&1; then
    MODE="pass"
    STORE_DIR="${PASSWORD_STORE_DIR:-$HOME/.password-store}"
    pass_show()   { pass show "$1"; }
    pass_insert() { pass insert -m -f "$1"; }
    pass_exists() { [ -f "${STORE_DIR}/$1.gpg" ]; }
elif command -v gopass.exe >/dev/null 2>&1; then
    MODE="gopass"
    if command -v cygpath >/dev/null 2>&1 && [ -n "${LOCALAPPDATA:-}" ]; then
        STORE_DIR="$(cygpath -u "$LOCALAPPDATA")/gopass/stores/root"
    else
        STORE_DIR="$HOME/AppData/Local/gopass/stores/root"
    fi
    pass_show()   { gopass.exe show -o "$1"; }
    pass_insert() { gopass.exe insert -m -f "$1"; }
    pass_exists() { gopass.exe ls --flat | tr -d '\r' | grep -Fxq "$1"; }
else
    err "pass も gopass も見つかりません。"
fi

# Git Bash ではネイティブexe(git-crypt.exe)に渡すパスをWindows形式にする
to_native() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# 端末がある場合のみ GPG_TTY を設定(パスフレーズ入力用)
if tty -s 2>/dev/null; then GPG_TTY="$(tty)"; export GPG_TTY; fi

# 一時鍵ファイルの安全な削除
TMP_DIR="$(mktemp -d)"
cleanup() {
    if [ -d "$TMP_DIR" ]; then
        find "$TMP_DIR" -type f | while IFS= read -r f; do
            if command -v shred >/dev/null 2>&1; then
                shred -u "$f" 2>/dev/null || rm -f "$f"
            else
                rm -f "$f"
            fi
        done
        rm -rf "$TMP_DIR" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# 鍵ファイル(生バイナリ)を Base64(改行なし) 文字列に変換
file_to_b64() {
    local src_file="$1"
    [ -s "$src_file" ] || err "Base64 変換対象の鍵ファイルが空または存在しません: $src_file"
    base64 -w0 "$src_file" 2>/dev/null || base64 "$src_file" | tr -d '\r\n'
}

# Base64 文字列を検証しつつ生バイナリファイルへ書き出す
b64_to_file() {
    local b64_str="$1"
    local out_file="$2"
    [ -n "$b64_str" ] || return 1
    printf '%s' "$b64_str" | tr -d '[:space:]' | base64 -d >"$out_file" 2>/dev/null || return 1
    [ -s "$out_file" ]
}

# git-crypt 鍵ファイルが存在し、エクスポート可能な状態か判定
is_gitcrypt_initialized() {
    local git_dir
    git_dir="$(git rev-parse --git-dir 2>/dev/null)" || return 1
    if [ -d "${git_dir}/git-crypt/keys" ] && [ -n "$(ls -A "${git_dir}/git-crypt/keys" 2>/dev/null)" ]; then
        return 0
    fi
    return 1
}

# ローカルの git-crypt 鍵を Base64 で取得
get_local_key_b64() {
    local out_file="$TMP_DIR/local_key.bin"
    rm -f "$out_file"
    if ! git crypt export-key "$(to_native "$out_file")"; then
        err "git-crypt の鍵エクスポートに失敗しました。リポジトリが初期化・アンロック済みか確認してください。"
    fi
    file_to_b64 "$out_file"
}

# pass / gopass にローカル鍵を登録
register_local_key_to_pass() {
    local entry="$1"
    local b64_val="$2"
    printf '%s\n' "$b64_val" | pass_insert "$entry"
}

# pass から取得したリモート鍵を使って git-crypt を初期化
init_gitcrypt_with_remote_key() {
    local remote_b64="$1"
    local key_file="$TMP_DIR/remote_key.bin"
    b64_to_file "$remote_b64" "$key_file" || err "pass から取得した鍵データのデコードに失敗しました。"

    if ! git crypt unlock "$(to_native "$key_file")"; then
        err "git-crypt unlock に失敗しました。鍵データやリポジトリ設定を確認してください。"
    fi
}

# 1. 設定ファイルの存在チェック
if [ ! -f "$JSON_FILE" ]; then
    err "設定ファイル '$JSON_FILE' が存在しません。"
fi

# 2. jq の確認
if ! command -v jq >/dev/null 2>&1; then
    err "jsonの解析に 'jq' コマンドが必要です。インストールしてください。"
fi

# 3. repo_name を抽出(Windows版jqが出力しうるCRは除去する)
REPOSITORY_NAME="$(jq -r '.repository_settings.repo_name' "$JSON_FILE" | tr -d '\r')"
if [ -z "$REPOSITORY_NAME" ] || [ "$REPOSITORY_NAME" = "null" ]; then
    err "json から repo_name を取得できませんでした。"
fi
ENTRY="git-crypt-key/${REPOSITORY_NAME}"

# 4. passがgitでリモートリポジトリに接続しているか & 遅れチェック
if [ -d "$STORE_DIR" ] && git -C "$STORE_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$STORE_DIR" remote | grep -q .; then
        git -C "$STORE_DIR" fetch --quiet 2>/dev/null || true
        if git -C "$STORE_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
            BEHIND_COUNT="$(git -C "$STORE_DIR" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)"
            if [ "${BEHIND_COUNT:-0}" -gt 0 ]; then
                err "passをリモートレポジトリと同期してください"
            fi
        fi
    fi
fi

# 5. Gitリポジトリ / git-crypt の確認
# 5.1 Gitリポジトリのチェック
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    err "現在のディレクトリはGitリポジトリではありません。"
fi
echo "${REPOSITORY_NAME}をGitリポジトリと認識しました。"

# 5.2 初期化状態に応じた鍵の同期・登録処理
if is_gitcrypt_initialized; then
    LOCAL_KEY="$(get_local_key_b64)"
    if pass_exists "$ENTRY"; then
        REMOTE_KEY="$(pass_show "$ENTRY" | tr -d '\r\n')"
        if [ "$LOCAL_KEY" = "$REMOTE_KEY" ]; then
            echo "登録済みです"
            exit 0
        else
            err "git-cryptのキーとpassに登録された$ENTRYが異なります。"
        fi
    else
        register_local_key_to_pass "$ENTRY" "$LOCAL_KEY"
        echo "passに$ENTRYを登録しました"
        exit 0
    fi
else
    if pass_exists "$ENTRY"; then
        REMOTE_KEY="$(pass_show "$ENTRY" | tr -d '\r\n')"
        init_gitcrypt_with_remote_key "$REMOTE_KEY"
        echo "git-cryptをpassのキー<$ENTRY>で初期化しました"
        exit 0
    else
        err "git-crypt initが未実行です。実行してください。"
    fi
fi
