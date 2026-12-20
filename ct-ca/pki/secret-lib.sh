#!/usr/bin/env bash
# pki/ のスクリプト共通: パスワード類の取得と、秘密を置く一時ディレクトリ
# (直接は実行しない。各スクリプトが source して使う)
#
# パスワードの取得元は、次の優先順位で決まる。どちらも1行目だけを使う(末尾の改行は除く)。
#   1. パスワードを書いたファイル(環境変数 *_PASSWORD_FILE)
#   2. pass(Debianの password-store)のエントリ(環境変数 *_PASS_ENTRY、または tfvars の service_settings.ca.pki.pass.*)
# どちらも指定が無ければ、呼び出し側が対話入力にする。
# パスワードは、コマンドライン引数には載せない(psで見えるため)。ファイルか、シェルの変数だけで扱う。

# 秘密を一時的に置くディレクトリを作って、そのパスを出力する。
# RAM上のtmpfs(/run/user/<UID>、/dev/shm)を優先する。削除は呼び出し側が trap で行う。
secure_tmpdir() {
    local base
    for base in "${XDG_RUNTIME_DIR:-}" /dev/shm; do
        if [[ -n "$base" && -d "$base" && -w "$base" ]]; then
            mktemp -d -p "$base" pki.XXXXXXXX
            return
        fi
    done
    mktemp -d
}

# secret_load <出力ファイル> <パスワードのファイル> <passのエントリ名>
#   戻り値 0: 取得して出力ファイルに書いた(権限は呼び出し側の umask による)
#   戻り値 1: ファイルもpassも指定されていない(呼び出し側で対話入力にする)
#   取得に失敗したときは、メッセージを出してスクリプトを終了する
secret_load() {
    local dest="$1" file="${2:-}" entry="${3:-}" value
    if [[ -n "$file" ]]; then
        [[ -r "$file" ]] || {
            echo "エラー: パスワードのファイルが読めません: $file" >&2
            exit 1
        }
        IFS= read -r value <"$file" || true
    elif [[ -n "$entry" ]]; then
        command -v pass >/dev/null || {
            echo "エラー: pass コマンドが見つかりません(エントリ: $entry)" >&2
            exit 1
        }
        value="$(pass show "$entry")" || {
            echo "エラー: pass からパスワードを取得できません: $entry" >&2
            echo "  まだ作っていない場合は ./gen-secrets.sh を実行してください" >&2
            echo "  ssh接続のときは、先に export GPG_TTY=\$(tty) が必要なことがあります" >&2
            exit 1
        }
        value="${value%%$'\n'*}"
    else
        return 1
    fi
    value="${value%$'\r'}"
    [[ -n "$value" ]] || {
        echo "エラー: パスワードが空です(${file:-$entry})" >&2
        exit 1
    }
    if ((${#value} < 16)); then
        echo "警告: パスワードが短いです(${#value}文字)。./gen-secrets.sh で長いものを作ることをお勧めします" >&2
    fi
    printf '%s' "$value" >"$dest"
}
