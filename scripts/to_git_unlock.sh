#!/bin/bash
# pass / gopass から git-crypt のキーを取り出して unlock する。
# Linux / Windows(Git Bash) 共用。リポジトリのルートで実行すること。
#   使い方: ./to_git_unlock.sh
set -euo pipefail

# git-gui から起動した Git Bash は GIT_DIR / GIT_WORK_TREE を設定している。
# これが残っていると、gopass が行うストア(別のリポジトリ)のgit操作が、
# 今いるリポジトリを見てしまい失敗する。解除しても、カレントのリポジトリは自動検出される。
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

JSON_FILE="$(pwd)/10_repository.json"

# --- pass / gopass の切り替え ---
if command -v pass >/dev/null 2>&1; then
    pass_show() { pass show "$1"; }
elif command -v gopass.exe >/dev/null 2>&1; then
    pass_show() { gopass.exe show -o "$1"; }
else
    echo "エラー: pass も gopass も見つかりません。" >&2
    exit 1
fi

# Git Bash ではネイティブexe(git-crypt.exe)に渡すパスをWindows形式にする
to_native() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# 端末がある場合のみ GPG_TTY を設定(パスフレーズ入力用)
if tty -s 2>/dev/null; then GPG_TTY="$(tty)"; export GPG_TTY; fi

# 1. 設定ファイルの存在チェック
if [ ! -f "$JSON_FILE" ]; then
    echo "エラー: 設定ファイル '$JSON_FILE' が存在しません。" >&2
    exit 1
fi

# 2. jq の確認
if ! command -v jq >/dev/null 2>&1; then
    echo "エラー: jsonの解析に 'jq' コマンドが必要です。インストールしてください。" >&2
    exit 1
fi

# 3. repo_name を抽出(Windows版jqが出力しうるCRは除去する)
REPOSITORY_NAME="$(jq -r '.repository_settings.repo_name' "$JSON_FILE" | tr -d '\r')"
if [ -z "$REPOSITORY_NAME" ] || [ "$REPOSITORY_NAME" = "null" ]; then
    echo "エラー: json から repo_name を取得できませんでした。" >&2
    exit 1
fi
TARGET_KEY="git-crypt-key/${REPOSITORY_NAME}"

# プロセス置換 <(...) はWindowsのネイティブexeに渡せないため、一時ファイルを使う

# 4. 鍵の書き出し(終了時に必ず削除)
KEY_DIR="$(mktemp -d)"
KEY_FILE="$KEY_DIR/key"
cleanup() {
    if [ -f "$KEY_FILE" ]; then
        if command -v shred >/dev/null 2>&1; then
            shred -u "$KEY_FILE" 2>/dev/null || rm -f "$KEY_FILE"
        else
            rm -f "$KEY_FILE"
        fi
    fi
    rmdir "$KEY_DIR" 2>/dev/null || true
}
trap cleanup EXIT

pass_show "$TARGET_KEY" | tr -d '\r\n' | base64 -d > "$KEY_FILE" || true
if [ ! -s "$KEY_FILE" ]; then
    echo "エラー: '${TARGET_KEY}' からキーを取得できませんでした。" >&2
    exit 1
fi

# 5. 秘密ファイルのアンロック
git-crypt unlock "$(to_native "$KEY_FILE")"
echo "unlock しました。"
