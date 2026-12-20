#!/bin/bash
# pass / gopass のストアの暗号化ファイルが、リポジトリとリモートに反映されている状態にする。
# Linux / Windows(Git Bash) 共用。どのディレクトリからでも実行できる。
#
# gopass.exe sync は、手動で置いたファイル(.securefiles/gpg-backup.tar.age など)を
# git add しない(警告するだけ)ため、暗号化ファイルの反映をこのスクリプトで確認する。
#
# 使い方: ./push_passstores.sh [オプション] [ストアのパス]
#
# ■ オプションなし: 望ましい状態に向けて、軽微な処理だけを実行する
#     実行する: fetch、fast-forwardでの取り込み、コミット済みの内容のpush
#     実行しない: 上記以外(報告のみ。理由と、実行するコマンドを表示する)
#     pushした場合は、リモート・ブランチ・コミット範囲・コミット一覧を必ず報告する。
#     pushしなかった場合は、pushに関する報告はしない。
# ■ オプション
#     --add       未追跡・変更のある暗号化ファイルを add・commit する。
#                 消えているファイルの削除、.gitignore で無視されているファイルの強制addは、
#                 実行前に確認する。
#     --rebase    ローカルとリモートが分岐しているとき、リモートの先頭に rebase する
#                 (衝突したら元に戻す)。
#     --dry-run   何も変更せず、実行予定の処理と、現在の問題を表示する(fetchのみ行う)。
#                 --check-only も同じ。
# ■ 終了コード: 0=すべて反映済み / 1=要対応あり(または、dry-runで実行予定あり) / 2=前提エラー
#
# 暗号化ファイルとみなすパターンは ENCRYPTED_PATTERNS で変更できる。
set -u -o pipefail

# git-gui から起動した Git Bash は GIT_DIR / GIT_WORK_TREE を設定している。
# これが残っていると、ストア(別のリポジトリ)のgit操作が、今いるリポジトリを見てしまう。
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

ENCRYPTED_PATTERNS=('*.gpg' '*.age')
SELF="$0"

DO_ADD=0
DO_REBASE=0
DRY_RUN=0
STORE_DIR=""

die() { echo "エラー: $*" >&2; exit 2; }

usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; }

for arg in "$@"; do
    case "$arg" in
        --add)                  DO_ADD=1 ;;
        --rebase)               DO_REBASE=1 ;;
        --dry-run|--check-only) DRY_RUN=1 ;;
        -h|--help)              usage; exit 0 ;;
        -*)                     die "不明なオプションです: $arg" ;;
        *)                      STORE_DIR="$arg" ;;
    esac
done

# --- ストアの場所(save_gitcrypt_key.sh と同じ判定) ---
if [ -z "$STORE_DIR" ]; then
    if command -v pass >/dev/null 2>&1; then
        STORE_DIR="${PASSWORD_STORE_DIR:-$HOME/.password-store}"
    elif command -v gopass.exe >/dev/null 2>&1; then
        if command -v cygpath >/dev/null 2>&1 && [ -n "${LOCALAPPDATA:-}" ]; then
            STORE_DIR="$(cygpath -u "$LOCALAPPDATA")/gopass/stores/root"
        else
            STORE_DIR="$HOME/AppData/Local/gopass/stores/root"
        fi
    else
        die "pass も gopass も見つかりません。ストアのパスを引数で指定してください。"
    fi
fi
STORE_DIR="${STORE_DIR%/}"

g() { git -C "$STORE_DIR" "$@"; }

# --- 前提の確認(満たせない場合は判定できないので、終了コード2) ---
[ -d "$STORE_DIR" ] || die "ストア '$STORE_DIR' が見つかりません。"
g rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "'$STORE_DIR' はgitリポジトリではありません。"
[ -z "$(g rev-parse --show-prefix)" ] || die "'$STORE_DIR' は、別のgitリポジトリの内側にあります。ストアのルートを指定してください。"

BRANCH="$(g symbolic-ref --quiet --short HEAD)" || die "ブランチがありません(detached HEAD)。"
REMOTE="$(g config --get "branch.${BRANCH}.remote" 2>/dev/null || true)"
[ -n "$REMOTE" ] || REMOTE="origin"
g remote get-url "$REMOTE" >/dev/null 2>&1 || die "リモート '$REMOTE' が登録されていません。"
REMOTE_REF="refs/remotes/${REMOTE}/${BRANCH}"

# --- 結果の記録 ---
DONE=()         # 実行した処理
PLANNED=()      # (dry-run)実行予定の処理
NOTICE=()       # 注意(失敗の詳細など)
PEND_REASON=()  # 未実施: 理由
PEND_CMD=()     # 未実施: 実行するコマンド

pend() { PEND_REASON+=("$1"); PEND_CMD+=("${2:-}"); }
notice() { NOTICE+=("$1"); }

# 処理を実行する(dry-runなら予定に記録するだけ)。$1=説明、以降=コマンド
act() {
    local desc="$1"; shift
    if [ "$DRY_RUN" -eq 1 ]; then
        PLANNED+=("$desc")
        return 0
    fi
    if "$@"; then
        DONE+=("$desc")
        return 0
    fi
    notice "失敗しました: $desc"
    return 1
}

# 確認する。対話できない場合は「いいえ」とみなす
confirm() {
    if [ ! -t 0 ]; then
        notice "確認が必要な処理ですが、対話できないため実行しませんでした: $1"
        return 1
    fi
    local ans
    read -r -p "$1 [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

is_encrypted_name() {
    local base="${1##*/}" pat
    for pat in "${ENCRYPTED_PATTERNS[@]}"; do
        # shellcheck disable=SC2053
        [[ "$base" == $pat ]] && return 0
    done
    return 1
}

list_lines() { printf '    - %s\n' "$@"; }

# 表示用のリモートURL(https://user:pass@host のような認証情報は除く)
remote_label() { g remote get-url "$REMOTE" 2>/dev/null | sed -E 's#(://)[^/@]*@#\1#'; }

PUSH_DONE=0; PUSH_OLD=""; PUSH_NEW=""; PUSH_COUNT=0; PUSH_LOG=(); PUSH_VERIFIED=0

# --- 状態の確認 ---
ENC_FILES=(); IGNORED=(); NEW=(); MODIFIED=(); DELETED=()
HAS_HEAD=1
scan() {
    ENC_FILES=(); IGNORED=(); NEW=(); MODIFIED=(); DELETED=()
    HAS_HEAD=1
    g rev-parse --verify -q HEAD >/dev/null 2>&1 || HAS_HEAD=0

    local find_args=() pat f rel
    for pat in "${ENCRYPTED_PATTERNS[@]}"; do
        [ "${#find_args[@]}" -gt 0 ] && find_args+=(-o)
        find_args+=(-name "$pat")
    done
    while IFS= read -r -d '' f; do
        ENC_FILES+=("${f#"$STORE_DIR"/}")
    done < <(find "$STORE_DIR" -path "$STORE_DIR/.git" -prune -o -type f \( "${find_args[@]}" \) -print0 | sort -z)

    for rel in "${ENC_FILES[@]+"${ENC_FILES[@]}"}"; do
        if g check-ignore -q -- "$rel" 2>/dev/null; then
            IGNORED+=("$rel")
        elif [ "$HAS_HEAD" -eq 0 ] || ! g cat-file -e "HEAD:$rel" 2>/dev/null; then
            NEW+=("$rel")
        elif ! g diff --quiet HEAD -- "$rel"; then
            MODIFIED+=("$rel")
        fi
    done

    # 追跡中だが、作業ツリーから無くなっている暗号化ファイル
    while IFS= read -r -d '' rel; do
        is_encrypted_name "$rel" && DELETED+=("$rel")
    done < <(g ls-files --deleted -z)
}

AHEAD=0; BEHIND=0; REMOTE_EXISTS=0
compute_relation() {
    if g rev-parse --verify -q "$REMOTE_REF" >/dev/null 2>&1; then
        REMOTE_EXISTS=1
        AHEAD="$(g rev-list --count "${REMOTE_REF}..HEAD" 2>/dev/null || echo 0)"
        BEHIND="$(g rev-list --count "HEAD..${REMOTE_REF}" 2>/dev/null || echo 0)"
    else
        REMOTE_EXISTS=0
        BEHIND=0
        if g rev-parse --verify -q HEAD >/dev/null 2>&1; then
            AHEAD="$(g rev-list --count HEAD)"
        else
            AHEAD=0
        fi
    fi
}

# --- 処理(act から呼ぶ) ---
commit_paths() {   # $1=メッセージ、以降=パス
    local msg="$1"; shift
    g add -- "$@" && g commit -q -m "$msg" -- "$@"
}
force_commit_paths() {
    local msg="$1"; shift
    g add -f -- "$@" && g commit -q -m "$msg" -- "$@"
}
remove_paths() {
    local msg="$1"; shift
    g rm -q -- "$@" && g commit -q -m "$msg" -- "$@"
}
do_rebase() {
    if g rebase --quiet "$REMOTE_REF" >/dev/null 2>&1; then
        return 0
    fi
    g rebase --abort >/dev/null 2>&1
    notice "rebase が衝突などで失敗したため、元に戻しました。"
    return 1
}

echo "ストア: $STORE_DIR  ブランチ: $BRANCH  リモート: $REMOTE"
[ "$DRY_RUN" -eq 1 ] && echo "(--dry-run: 何も変更しません)"

scan
[ "${#ENC_FILES[@]}" -gt 0 ] || die "暗号化ファイルが1件も見つかりません。ストアの場所を確認してください。"
echo "暗号化ファイル: ${#ENC_FILES[@]} 件(追跡外 ${#NEW[@]} / 変更 ${#MODIFIED[@]} / 無視 ${#IGNORED[@]} / 消失 ${#DELETED[@]})"

# 1. fetch(軽微: リモート追跡ブランチを更新するだけ)
FETCH_OK=1
if ! g fetch --quiet "$REMOTE" 2>/dev/null; then
    FETCH_OK=0
    notice "リモート '$REMOTE' に接続できませんでした(fetch失敗)。リモートとの比較・pushは行えません。"
fi

# 2. 暗号化ファイルのコミット(--add のときだけ)
PLAN_COMMIT=0
if [ "$DO_ADD" -eq 1 ]; then
    files=()
    [ "${#NEW[@]}" -gt 0 ] && files+=("${NEW[@]}")
    [ "${#MODIFIED[@]}" -gt 0 ] && files+=("${MODIFIED[@]}")
    if [ "${#files[@]}" -gt 0 ]; then
        echo "[add] 追加・更新する暗号化ファイル:"; list_lines "${files[@]}"
        act "暗号化ファイル ${#files[@]} 件を add・commit" commit_paths "暗号化ファイルを追加・更新" "${files[@]}" && PLAN_COMMIT=1
    fi

    if [ "${#DELETED[@]}" -gt 0 ]; then
        echo "[確認] 追跡中の暗号化ファイルが、作業ツリーから無くなっています(誤って消した可能性があります):"
        list_lines "${DELETED[@]}"
        if [ "$DRY_RUN" -eq 1 ]; then
            PLANNED+=("(確認のうえ)消えている暗号化ファイル ${#DELETED[@]} 件の削除をcommit")
            PLAN_COMMIT=1
        elif confirm "これらの削除を、リポジトリにも反映(commit)しますか?"; then
            act "暗号化ファイル ${#DELETED[@]} 件の削除をcommit" remove_paths "暗号化ファイルを削除" "${DELETED[@]}" && PLAN_COMMIT=1
        fi
    fi

    if [ "${#IGNORED[@]}" -gt 0 ]; then
        echo "[確認] .gitignore で無視されている暗号化ファイルがあります(通常のaddでは追加されません):"
        list_lines "${IGNORED[@]}"
        if [ "$DRY_RUN" -eq 1 ]; then
            PLANNED+=("(確認のうえ).gitignoreを無視して、暗号化ファイル ${#IGNORED[@]} 件を強制add・commit")
            PLAN_COMMIT=1
        elif confirm ".gitignore を無視して、これらを強制的に追加(commit)しますか?"; then
            act "暗号化ファイル ${#IGNORED[@]} 件を強制add・commit" force_commit_paths "暗号化ファイルを追加(強制)" "${IGNORED[@]}" && PLAN_COMMIT=1
        fi
    fi
fi

# 3. リモートとの関係(fast-forwardの取り込み、rebase、push)
PLAN_PUSH=0
if [ "$FETCH_OK" -eq 1 ]; then
    compute_relation
    # dry-run では、予定のcommitを加味する
    if [ "$DRY_RUN" -eq 1 ] && [ "$PLAN_COMMIT" -eq 1 ]; then AHEAD=$((AHEAD + 1)); fi

    if [ "$BEHIND" -gt 0 ] && [ "$AHEAD" -eq 0 ]; then
        # 軽微: fast-forward での取り込み
        if act "リモートの更新 ${BEHIND} コミットを取り込み(fast-forward)" g merge --ff-only --quiet "$REMOTE_REF"; then
            [ "$DRY_RUN" -eq 1 ] || compute_relation
            [ "$DRY_RUN" -eq 1 ] && BEHIND=0
        fi
    elif [ "$BEHIND" -gt 0 ] && [ "$AHEAD" -gt 0 ] && [ "$DO_REBASE" -eq 1 ]; then
        if act "ローカル ${AHEAD} コミットを、リモートの先頭に rebase" do_rebase; then
            [ "$DRY_RUN" -eq 1 ] && BEHIND=0
            [ "$DRY_RUN" -eq 1 ] || compute_relation
        fi
    fi

    if [ "$AHEAD" -gt 0 ] && [ "$BEHIND" -eq 0 ]; then
        if [ "$REMOTE_EXISTS" -eq 0 ]; then
            desc="リモート '$REMOTE' にブランチ '$BRANCH' を作成してpush(${AHEAD} コミット)"
        else
            desc="リモート '$REMOTE' のブランチ '$BRANCH' にpush(${AHEAD} コミット)"
        fi
        if [ "$DRY_RUN" -eq 1 ]; then
            PLANNED+=("$desc")
            PLAN_PUSH=1
        else
            PUSH_OLD="$(g rev-parse --verify -q "$REMOTE_REF" 2>/dev/null || true)"
            if g push --quiet -u "$REMOTE" "$BRANCH"; then
                PUSH_DONE=1
                PUSH_NEW="$(g rev-parse HEAD)"
                PUSH_COUNT="$AHEAD"
                if [ -n "$PUSH_OLD" ]; then
                    mapfile -t PUSH_LOG < <(g log --oneline --no-decorate -n 10 "${PUSH_OLD}..HEAD")
                else
                    mapfile -t PUSH_LOG < <(g log --oneline --no-decorate -n 10)
                fi
            else
                notice "失敗しました: リモート '$REMOTE' のブランチ '$BRANCH' へのpush"
            fi
        fi
    fi
fi

# --- 最終確認(実行した場合は、状態を取り直して判定する) ---
if [ "$DRY_RUN" -eq 0 ]; then
    scan
    [ "$FETCH_OK" -eq 1 ] && compute_relation
fi

# dry-run では、予定として扱う項目は未実施に数えない
skip_new=0; skip_del=0; skip_ign=0
if [ "$DRY_RUN" -eq 1 ] && [ "$DO_ADD" -eq 1 ]; then
    skip_new=1
    skip_del=1   # 確認のうえ実行予定
    skip_ign=1   # 確認のうえ実行予定
fi

if [ "$skip_new" -eq 0 ] && [ $(( ${#NEW[@]} + ${#MODIFIED[@]} )) -gt 0 ]; then
    list=(); [ "${#NEW[@]}" -gt 0 ] && list+=("${NEW[@]/#/追跡外: }"); [ "${#MODIFIED[@]}" -gt 0 ] && list+=("${MODIFIED[@]/#/変更あり: }")
    reason=$'リポジトリに含まれていない暗号化ファイルがあります。\n'"$(list_lines "${list[@]}")"
    if [ "$DO_ADD" -eq 1 ]; then
        reason+=$'\n  (--add を指定しましたが、反映できませんでした)'
    else
        reason+=$'\n  コミットは大きな状態変化のため、--add を指定したときだけ行います。'
    fi
    pend "$reason" "$SELF --add \"$STORE_DIR\""
fi
if [ "$skip_del" -eq 0 ] && [ "${#DELETED[@]}" -gt 0 ]; then
    reason=$'追跡中の暗号化ファイルが、作業ツリーから無くなっています(リモートには残っています)。\n'"$(list_lines "${DELETED[@]}")"
    pend "$reason" "誤って消した場合(復元): git -C \"$STORE_DIR\" checkout -- <ファイル>"$'\n'"削除を反映する場合(確認あり): $SELF --add \"$STORE_DIR\""
fi
if [ "$skip_ign" -eq 0 ] && [ "${#IGNORED[@]}" -gt 0 ]; then
    reason=$'.gitignore で無視されている暗号化ファイルがあり、リポジトリに含まれません。\n'"$(list_lines "${IGNORED[@]}")"
    pend "$reason" ".gitignore を見直す、または(確認あり): $SELF --add \"$STORE_DIR\""
fi

if [ "$FETCH_OK" -eq 0 ]; then
    pend "リモートとの比較ができないため、反映済みかを確認できません。ネットワークと認証を確認して、もう一度実行してください。" \
         "git -C \"$STORE_DIR\" fetch $REMOTE"
else
    if [ "$BEHIND" -gt 0 ] && [ "$AHEAD" -gt 0 ]; then
        if [ "$DO_REBASE" -eq 1 ]; then
            pend "ローカル(${AHEAD} コミット)とリモート(${BEHIND} コミット)が分岐しており、rebase できませんでした(同じファイルが両方で更新された可能性があります)。元の状態に戻してあります。" \
                 "git -C \"$STORE_DIR\" pull --rebase"$'\n'"(衝突を解決したら: git -C \"$STORE_DIR\" rebase --continue、やめるなら: git -C \"$STORE_DIR\" rebase --abort)"
        else
            pend "ローカル(${AHEAD} コミット)とリモート(${BEHIND} コミット)が分岐しています。履歴を書き換える rebase は、大きな状態変化のため自動では行いません。" \
                 "$SELF --rebase \"$STORE_DIR\""$'\n'"または手動で: git -C \"$STORE_DIR\" pull --rebase"
        fi
    elif [ "$BEHIND" -gt 0 ]; then
        pend "リモートが ${BEHIND} コミット進んでいますが、取り込めませんでした(作業ツリーの変更との衝突など)。" \
             "git -C \"$STORE_DIR\" status"$'\n'"git -C \"$STORE_DIR\" pull"
    elif [ "$AHEAD" -gt 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        pend "ローカルに ${AHEAD} コミットが残っています(push できませんでした)。" "git -C \"$STORE_DIR\" push -u $REMOTE $BRANCH"
    fi

    # リモートそのものに、HEADのコミットがあるかを確認する(dry-runでは、予定がなければ確認する)
    if [ "$DRY_RUN" -eq 0 ] || { [ "${#PLANNED[@]}" -eq 0 ] && [ "${#PEND_REASON[@]}" -eq 0 ]; }; then
        HEAD_SHA="$(g rev-parse HEAD 2>/dev/null || true)"
        REMOTE_SHA="$(g ls-remote "$REMOTE" "refs/heads/${BRANCH}" 2>/dev/null | cut -f1)"
        [ -n "$REMOTE_SHA" ] && [ "$REMOTE_SHA" = "$HEAD_SHA" ] && PUSH_VERIFIED=1
        if [ -z "$REMOTE_SHA" ] || [ "$REMOTE_SHA" != "$HEAD_SHA" ]; then
            if [ "${#PEND_REASON[@]}" -eq 0 ]; then
                pend "リモートのブランチ '$BRANCH' が、ローカルのHEADと一致しません(リモート: ${REMOTE_SHA:-なし} / ローカル: ${HEAD_SHA:-なし})。" \
                     "git -C \"$STORE_DIR\" status -sb"
            fi
        fi
    fi
fi

# 暗号化ファイル以外の未コミットの変更(触らない。報告のみ)
while IFS= read -r -d '' entry; do
    p="${entry:3}"
    is_encrypted_name "$p" || OTHER+=("$entry")
done < <(g status --porcelain -z --no-renames --untracked-files=all)
if [ "${OTHER+set}" = "set" ] && [ "${#OTHER[@]}" -gt 0 ]; then
    notice "暗号化ファイル以外に、未コミットの変更があります(このスクリプトは触りません): $(printf '%s ' "${OTHER[@]}")"
fi

# --- 報告 ---
# push した場合は、必ず報告する。何も行わなかった場合は、余計な報告をしない。
if [ "$PUSH_DONE" -eq 1 ] || [ "${#DONE[@]}" -gt 0 ] || [ "${#PLANNED[@]}" -gt 0 ] \
   || [ "${#PEND_REASON[@]}" -gt 0 ] || [ "${#NOTICE[@]}" -gt 0 ]; then
    echo
    echo "== 結果 =="
fi

if [ "$PUSH_DONE" -eq 1 ]; then
    echo "pushしました:"
    echo "  リモート: $REMOTE ($(remote_label))  ブランチ: $BRANCH"
    if [ -n "$PUSH_OLD" ]; then
        echo "  範囲: ${PUSH_OLD:0:7}..${PUSH_NEW:0:7}(${PUSH_COUNT} コミット)"
    else
        echo "  範囲: (新規ブランチ) ..${PUSH_NEW:0:7}(${PUSH_COUNT} コミット)"
    fi
    if [ "${#PUSH_LOG[@]}" -gt 0 ]; then
        printf '    - %s\n' "${PUSH_LOG[@]}"
        [ "$PUSH_COUNT" -gt "${#PUSH_LOG[@]}" ] && echo "    (ほか $((PUSH_COUNT - ${#PUSH_LOG[@]})) コミット)"
    fi
    if [ "$PUSH_VERIFIED" -eq 1 ]; then
        echo "  確認: リモートのブランチが、ローカルのHEADと一致しています。"
    else
        echo "  確認: リモートのブランチが、ローカルのHEADと一致していません(下の未実施の項目を参照)。"
    fi
fi

if [ "${#DONE[@]}" -gt 0 ]; then
    echo "実行した処理:"
    printf '  - %s\n' "${DONE[@]}"
fi

if [ "${#PLANNED[@]}" -gt 0 ]; then
    echo "実行予定の処理:"
    printf '  - %s\n' "${PLANNED[@]}"
fi

if [ "${#PEND_REASON[@]}" -gt 0 ]; then
    echo
    echo "未実施(要対応): ${#PEND_REASON[@]} 件"
    for i in "${!PEND_REASON[@]}"; do
        printf '  [%d] %s\n' "$((i + 1))" "${PEND_REASON[$i]}"
        if [ -n "${PEND_CMD[$i]}" ]; then
            echo "      実行するコマンド:"
            printf '%s\n' "${PEND_CMD[$i]}" | sed 's/^/        /'
        fi
    done
fi

if [ "${#NOTICE[@]}" -gt 0 ]; then
    echo
    echo "注意:"
    printf '  - %s\n' "${NOTICE[@]}"
fi

echo
if [ "${#PEND_REASON[@]}" -gt 0 ]; then
    echo "要対応: 上記の未実施の項目を確認してください。"
    exit 1
elif [ "$DRY_RUN" -eq 1 ] && [ "${#PLANNED[@]}" -gt 0 ]; then
    echo "dry-run: 上記の処理が、実行されていません。"
    exit 1
fi
echo "OK: 暗号化ファイル ${#ENC_FILES[@]} 件すべてが、リモート '$REMOTE' のブランチ '$BRANCH' に反映されています。"
exit 0
