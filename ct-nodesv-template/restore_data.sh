#!/usr/bin/env bash
# PVEホスト上のバックアップ(tar.gz)を、新しいコンテナの対応する各マウントポイントに展開・復元する。
# (存在確認・チェックサム検証・展開・ファイル数検証はすべてPVEホスト上で実行)
#
#   使い方: ./restore_data.sh <環境> [--force]      例: ./restore_data.sh dev
#     <環境>    env/<環境>.tfvars.json の環境。環境変数 NODEAPP_ENV でも指定できる
#     --force   チェックサムファイル(mpX.tar.gz.sha256)が無くても、検証を省略して復元する。
#               (既定では、チェックサムファイルが無いと中断する。ファイルがあるのに不一致の場合は --force でも中断する)
#   復元の前に、復元先を全削除してよいかの確認(y/N)がある。

set -euo pipefail

FORCE=0
NODEAPP_ENV="${NODEAPP_ENV:-}"
for arg in "$@"; do
  case "$arg" in
    --force)   FORCE=1 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    -*)        echo "エラー: 不明な引数です: $arg" >&2; exit 2 ;;
    *)         NODEAPP_ENV="$arg" ;;
  esac
done
[[ -n "$NODEAPP_ENV" ]] || { echo "エラー: 環境を指定してください(例: ./restore_data.sh dev)" >&2; exit 2; }

cd "$(dirname "$0")"

# ---- 環境(OpenTofu の workspace)の設定ファイルから値を取得する関数 ----
#   環境は第1引数か、環境変数 NODEAPP_ENV で指定する(例: dev)
ENV_FILE="env/${NODEAPP_ENV}.tfvars.json"
tfvar_section() {
  python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], {}).get(sys.argv[3], ''))" "$ENV_FILE" "$1" "$2"
}
tfvar_node()   { tfvar_section node_settings "$1"; }
tfvar_backup() { tfvar_section backup_settings "$1"; }
tfvar_lxc()    { tfvar_section lxc_settings "$1"; }

# 設定ファイルの存在チェック
[[ -f "$ENV_FILE" ]] || { echo "エラー: $ENV_FILE が見つかりません(環境の指定を確認してください)" >&2; exit 1; }

VMID="$(tfvar_lxc vm_id)"
NAME="$(tfvar_lxc hostname)"
PVE_HOST="$(tfvar_node node_name)"
BACKUP_OUTDIR="$(tfvar_backup backup_outdir)"

[[ -n "$VMID" ]]          || { echo "エラー: JSON内に vm_id が定義されていません" >&2; exit 1; }
[[ -n "$PVE_HOST" ]]      || { echo "エラー: JSON内に node_name が定義されていません" >&2; exit 1; }
[[ -n "$BACKUP_OUTDIR" ]] || { echo "エラー: JSON内に backup_outdir が定義されていません" >&2; exit 1; }

# 【要件】バックアップはPVEホスト側にある。絶対パスならそのまま、相対パスなら /root 配下
case "$BACKUP_OUTDIR" in
  /*) BASE_OUT_DIR="$BACKUP_OUTDIR" ;;
  *)  BASE_OUT_DIR="/root/${BACKUP_OUTDIR}" ;;
esac

# 【要件】ホストの指定ディレクトリ内のコンテナID,名称ディレクトリを特定
OUT_DIR="${BASE_OUT_DIR}/${VMID}_${NAME}"

pve() { ssh -o BatchMode=yes -o ConnectTimeout=10 "root@${PVE_HOST}" "$@"; }
die() { echo "エラー: $*" >&2; exit 1; }

pve true || die "root@${PVE_HOST} にSSHできません"
status_line=$(pve "pct status ${VMID}") || die "コンテナ ${VMID} が見つかりません"

# 【要件】レストア開始時にコンテナが停止していることを確認
if [[ "$status_line" == *running* ]]; then
  die "コンテナ ${VMID} が起動しています。復元を安全に行うため処理を中断します。"
fi

# 【要件】PVEホストの指定ディレクトリにコンテナID,名称のディレクトリがあることを確認
pve "test -d '${OUT_DIR}'" || die "バックアップディレクトリがPVEホスト(${PVE_HOST})上に見つかりません: ${OUT_DIR}"

config=$(pve "pct config ${VMID}")
mapfile -t mp_lines < <(grep -E "^mp[0-9]+:" <<< "$config" || true)
[[ ${#mp_lines[@]} -gt 0 ]] || die "コンテナ ${VMID} にマウントポイントが設定されていません"

echo "== 確認: ノード root@${PVE_HOST} / コンテナ ${VMID} (${NAME})"
echo "   バックアップ元(PVEホスト上): ${OUT_DIR}"

# 事前に全マウントポイントのバックアップファイルの存在を確認
echo "== バックアップファイルの存在確認中..."
for line in "${mp_lines[@]}"; do
  mp_id=$(echo "$line" | cut -d':' -f1)
  ARCHIVE="${OUT_DIR}/${mp_id}.tar.gz"

  pve "test -f '${ARCHIVE}'" || die "復元に必要なバックアップファイルが見つかりません: ${ARCHIVE}"

  # チェックサム検証(PVEホスト上で実行)
  if pve "test -f '${ARCHIVE}.sha256'"; then
    pve "cd '${OUT_DIR}' && sha256sum -c '${mp_id}.tar.gz.sha256'" || die "チェックサム不一致: ${ARCHIVE}"
  elif [[ "$FORCE" -eq 1 ]]; then
    echo "   - 警告: ${mp_id}.tar.gz.sha256 が無いため、チェックサム検証を省略します(--force)" >&2
  else
    die "チェックサムファイルが見つかりません: ${ARCHIVE}.sha256 (検証せずに復元する場合は --force を指定してください)"
  fi
  echo "   - OK: ${mp_id}.tar.gz"
done

# 【確認】復元先の中身を全削除するため、実行前に確認する
echo
echo "== 警告: 次のマウントポイントの中身を【すべて削除】し、バックアップの内容で置き換えます"
for line in "${mp_lines[@]}"; do
  mp_id=$(echo "$line" | cut -d':' -f1)
  mp_path=$(echo "$line" | sed -E 's/.*,mp=([^,]+).*/\1/')
  echo "   - ${mp_id}: コンテナ内 ${mp_path}  <=  ${OUT_DIR}/${mp_id}.tar.gz"
done
[[ -t 0 ]] || die "確認の入力ができません。端末から実行してください。"
read -r -p "コンテナ ${VMID} (${NAME}) に復元してよろしいですか? [y/N] " answer
[[ "$answer" =~ ^[Yy]$ ]] || { echo "中止しました。"; exit 1; }
echo

echo "== ボリュームをマウントします"
pve "pct mount ${VMID}" >/dev/null
# 途中で失敗してもマウントしたままにならないよう、終了時に必ずアンマウントする
trap 'pve "pct unmount ${VMID}" >/dev/null 2>&1 || true' EXIT

LXC_DIR=$(pve "grep -E '^lxc.lxcPATH' /etc/pve/lxc.conf 2>/dev/null" | awk '{print $3}' || echo "/var/lib/lxc")

# 各ボリュームの中身を消去してデータを復元
for line in "${mp_lines[@]}"; do
  mp_id=$(echo "$line" | cut -d':' -f1)
  mp_path=$(echo "$line" | sed -E 's/.*,mp=([^,]+).*/\1/')
  DST="${LXC_DIR}/${VMID}/rootfs${mp_path}"
  ARCHIVE="${OUT_DIR}/${mp_id}.tar.gz"

  echo "== 復元処理中 [${mp_id} -> ${mp_path}]"
  pve "mountpoint -q '${DST}'" || die "${mp_path} が独立したボリュームとしてマウントされていません"

  # 【要件】マウントポイントになるディレクトリ（中身）を消去
  echo "   - 復元先ディレクトリの初期化中..."
  pve "find '${DST}' -mindepth 1 -delete"

  # 【要件】tar.gzからデータ復元(PVEホスト上のファイルを直接展開)
  # GNU tar のオプションは --numeric-owner (--numeric-ids は rsync のオプション)
  echo "   - データを展開中..."
  pve "tar --numeric-owner -xpzf '${ARCHIVE}' -C '${DST}'"

  # 検証(すべてPVEホスト上で実行)
  dst_files=$(pve "find '${DST}' ! -type d | wc -l")
  arc_files=$(pve "tar -tzvf '${ARCHIVE}' | grep -vc '^d' || true")
  [[ "$dst_files" == "$arc_files" ]] || die "${mp_id} の復元ファイル数が一致しません (復元先: ${dst_files} / アーカイブ: ${arc_files})"
  echo "   - 復元完了 (ファイル数: ${dst_files})"
done

echo "== すべてのマウントポイントの復元が正常に完了しました =="
