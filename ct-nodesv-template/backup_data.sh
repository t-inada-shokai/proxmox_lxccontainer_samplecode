#!/usr/bin/env bash
# コンテナのデータ用ボリュームの中身を、マウントポイントごとにディレクトリ分けして
# PVEホスト上にバックアップする。(tar/gzip/sha256sum はすべてPVEホスト上で実行)
#
#   使い方: ./backup_data.sh <環境>      例: ./backup_data.sh dev
#   (環境は env/<環境>.tfvars.json。環境変数 NODEAPP_ENV でも指定できる)

set -euo pipefail

NODEAPP_ENV="${1:-${NODEAPP_ENV:-}}"
[[ -n "$NODEAPP_ENV" ]] || { echo "エラー: 環境を指定してください(例: ./backup_data.sh dev)" >&2; exit 2; }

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

# 各設定をJSONから厳格に読み込み
VMID="$(tfvar_lxc vm_id)"
NAME="$(tfvar_lxc hostname)"
PVE_HOST="$(tfvar_node node_name)"
BACKUP_OUTDIR="$(tfvar_backup backup_outdir)"

[[ -n "$VMID" ]]          || { echo "エラー: JSON内に vm_id が定義されていません" >&2; exit 1; }
[[ -n "$PVE_HOST" ]]      || { echo "エラー: JSON内に node_name が定義されていません" >&2; exit 1; }
[[ -n "$BACKUP_OUTDIR" ]] || { echo "エラー: JSON内に backup_outdir が定義されていません" >&2; exit 1; }

# 【要件】保存先は PVEホスト側。絶対パスならそのまま、相対パスなら root のホーム(/root)配下
case "$BACKUP_OUTDIR" in
  /*) BASE_OUT_DIR="$BACKUP_OUTDIR" ;;
  *)  BASE_OUT_DIR="/root/${BACKUP_OUTDIR}" ;;
esac

# 【要件】ホストの指定ディレクトリにコンテナのID,名称で保存するためのパス
OUT_DIR="${BASE_OUT_DIR}/${VMID}_${NAME}"

pve() { ssh -o BatchMode=yes -o ConnectTimeout=10 "root@${PVE_HOST}" "$@"; }
die() { echo "エラー: $*" >&2; exit 1; }

# PVEホストおよびコンテナの確認
pve true || die "root@${PVE_HOST} にSSHできません"
status_line=$(pve "pct status ${VMID}") || die "コンテナ ${VMID} がノード ${PVE_HOST} に見つかりません"

# 【要件】バックアップ開始時にコンテナが停止していることを確認
if [[ "$status_line" == *running* ]]; then
  die "コンテナ ${VMID} が起動しています。バックアップを行うには先に停止してください。"
fi

config=$(pve "pct config ${VMID}")
mapfile -t mp_lines < <(grep -E "^mp[0-9]+:" <<< "$config" || true)
[[ ${#mp_lines[@]} -gt 0 ]] || die "コンテナ ${VMID} にマウントポイント(mpX)が設定されていません"

echo "== 確認: ノード root@${PVE_HOST} / コンテナ ${VMID} (${NAME})"
echo "   保存先(PVEホスト上): ${OUT_DIR}"

echo "== ボリュームをマウントします"
pve "pct mount ${VMID}" >/dev/null
# 途中で失敗してもマウントしたままにならないよう、終了時に必ずアンマウントする
trap 'pve "pct unmount ${VMID}" >/dev/null 2>&1 || true' EXIT

LXC_DIR=$(pve "grep -E '^lxc.lxcPATH' /etc/pve/lxc.conf 2>/dev/null" | awk '{print $3}' || echo "/var/lib/lxc")
pve "mkdir -p '${OUT_DIR}'"

# マウントポイントごとにループ処理してバックアップ
for line in "${mp_lines[@]}"; do
  mp_id=$(echo "$line" | cut -d':' -f1)
  mp_path=$(echo "$line" | sed -E 's/.*,mp=([^,]+).*/\1/')
  SRC="${LXC_DIR}/${VMID}/rootfs${mp_path}"

  echo "== バックアップ中 [${mp_id} -> ${mp_path}]"
  pve "mountpoint -q '${SRC}'" || die "${mp_path} が独立したボリュームとしてマウントされていません"

  # 【要件】マウントポイント毎にファイル名（mpX.tar.gz）で保存
  OUT="${OUT_DIR}/${mp_id}.tar.gz"

  # PVEホスト上で直接ファイルに書き出す(controller経由のストリームは使わない)
  # GNU tar のオプションは --numeric-owner (--numeric-ids は rsync のオプション)
  pve "tar --numeric-owner -C '${SRC}' -czpf '${OUT}.part' . && mv '${OUT}.part' '${OUT}'"

  # 検証(すべてPVEホスト上で実行)
  pve "gzip -t '${OUT}'"
  src_files=$(pve "find '${SRC}' ! -type d | wc -l")
  arc_files=$(pve "tar -tzvf '${OUT}' | grep -vc '^d' || true")
  [[ "$src_files" == "$arc_files" ]] || die "${mp_id} のファイル数が一致しません (元: ${src_files} / アーカイブ: ${arc_files})"

  pve "cd '${OUT_DIR}' && sha256sum '${mp_id}.tar.gz' > '${mp_id}.tar.gz.sha256'"
  echo "   完了: ${mp_id}.tar.gz (ファイル数: ${arc_files})"
done

echo "== すべてのバックアップが正常に完了しました =="
