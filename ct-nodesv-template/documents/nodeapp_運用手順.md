# nodeapp 運用手順(ct-nodesv-* 共通)

Node.js アプリの LXC を、`./nodeapp` のコマンド一つで作成・配置・運用する。リポジトリのルートで実行する。

- 作成: 2026-12-16
- 前提: ct-controller に tofu、ansible-playbook、python3、git、git-crypt、ssh(PVE ノードと LXC に root で鍵認証)。
  DNS の自動登録には `entry-dns.sh` の前提(nsupdate、dig、pass、jq)も要る
- 秘密情報(API トークン、アプリの秘密の環境変数、state)は git-crypt で暗号化する。作業前に `./to_git_unlock.sh`

## 1. 環境

環境(dev、home-prod、客先名など)ごとに、OpenTofu の workspace と次のファイルを持つ。

| ファイル | 中身 | git-crypt |
| --- | --- | --- |
| `env/<環境>.tfvars.json` | 接続先、ノード、vm_id、IP、ドメイン、リソース、`service_settings` | なし |
| `env/<環境>.secret.tfvars.json` | `pm_api_token` | あり |
| `env/<環境>.app.secret.env` | アプリの環境変数(`KEY=VALUE`)。LXC の `/etc/<アプリ名>/env` になる | あり |
| `terraform.tfstate.d/<環境>/` | state | あり |

### service_settings の項目

| 項目 | 既定 | 内容 |
| --- | --- | --- |
| `node_major` | 26 | NodeSource の Node.js のメジャー版 |
| `app.name` | (必須) | アプリ名。ユーザー名、`/opt/<名>`、`/var/data/<名>`、`<名>.service` に使う |
| `app.port` | 3000 | Node.js の待ち受けポート(`PORT`) |
| `app.keep_releases` | 3 | 残すリリースの数 |
| `app.force_rebuild` | false | true にすると、同じソースでもビルドし直す |
| `app.legacy_paths` | [] | 以前の構成の残りで、削除するパス |
| `tls.ca_root_file` | (必須) | 私設 CA のルート証明書(相対パスはリポジトリから) |
| `tls.acme_directory_url` | (必須) | ACME の URL |
| `nodeapp.protected` | false | 本番は true(migrate の元にするとき警告) |
| `nodeapp.dns_auto` | true | false なら DNS を自動登録しない(客先など) |
| `nodeapp.replication.target` | なし | 指定すると `pvesr` でレプリケーションを作る(例: `pve-nas`) |
| `nodeapp.replication.schedule` | `*/15` | レプリケーションの間隔 |

FQDN は `<lxc_settings.hostname>.<lxc_settings.net.ip_domain>`。

## 2. 配置(コマンド一つ)

```bash
cd ~/ct-nodesv-myapp
./to_git_unlock.sh            # 初回・clone 直後
./nodeapp deploy dev
```

`deploy` がすること:

1. `app/package.json` に `start` があるか確認
2. `tofu workspace select dev` → `tofu plan` → **LXC の削除・作り直しが出たら止める** → `tofu apply`
3. FQDN が LXC の IP に解決できなければ `entry-dns.sh -a` で登録
4. (設定があれば)プールとレプリケーションを作る
5. playbook: Node.js、nginx、証明書(certbot、http-01)、ユーザー、`app/` を `/opt/<名>/releases/<ソースのハッシュ>/` に展開 → `npm ci` → `npm run build` → `npm prune --omit=dev` → `current` を付け替えて再起動
6. `http://127.0.0.1:<PORT><healthPath>` を確認。**失敗したら前のリリースに戻して止まる**
7. `https://<FQDN>/` の応答を確認

同じソースで再実行しても、ビルドはやり直さない(ソースのハッシュがリリース名)。

## 3. 日常の操作

| コマンド | 内容 |
| --- | --- |
| `./nodeapp status dev` | LXC・サービスの状態、current / previous のリリース、Node の版、HTTPS の応答 |
| `./nodeapp logs dev [-f]` | `journalctl -u <名>` |
| `./nodeapp restart dev` | アプリの再起動と応答確認 |
| `./nodeapp rollback dev` | current と previous を入れ替えて再起動(次の deploy で `app/` の版に戻る) |
| `./nodeapp stop dev` / `start dev` | LXC ごと停止・起動 |

## 4. 環境を足す・移す

```bash
# 例: 自宅の本番ノード(pve-prod)に home-prod を作る
./nodeapp env-add home-prod --from dev --vmid 9001 --ip 10.0.9.1/16 --node pve-prod --hostname ct-nodesv-myapp-prod
#   env/home-prod.tfvars.json を確認・修正(protected を true、リソースなど)
#   env/home-prod.app.secret.env に本番用の値

./nodeapp migrate dev home-prod           # dev を止め、/var/data を退避、home-prod を作って配置し、データを書き戻す
./nodeapp migrate dev home-prod --no-data # データは移さない
```

- `migrate` は、元の環境を停止したまま残す(問題があれば `./nodeapp start dev` で戻せる)。
- データの退避・書き戻しは `backup_data.sh <環境>` / `restore_data.sh <環境>`(PVE ノード上の `backup_outdir/<vmid>_<hostname>/mpX.tar.gz`)。
  ノードが違う場合は、`scp -3` で ct-controller 経由でコピーする。
- 別のクラスタ(客先)へ移す場合は `--endpoint` を付け、`env/<客先>.secret.tfvars.json` にそのクラスタの API トークンを書く。
  DNS・CA・ネットワークが違うので、`tls`、`ip_dns`、`ip_domain`、`nodeapp.dns_auto` を見直す(Runbook 草案 14 章)。

## 5. 新しいアプリを作る

```bash
cd ~/ct-nodesv-myapp
./nodeapp new memo --vmid 7001 --ip 10.0.7.1/16      # ../ct-nodesv-memo を作る(このリポジトリが雛形)
cd ../ct-nodesv-memo
./save_gitcrypt_key.sh
# AI が書いたコードを app/ に置く(規約は documents/AIに渡す規約.md)
git add -A && git-crypt status -e && git commit -m "memo: 初版"
# Gitea にリポジトリを作って remote を追加し、push
./nodeapp deploy dev
```

## 6. 手で実行する場合

```bash
tofu workspace select dev
tofu plan -var-file=env/dev.tfvars.json -var-file=env/dev.secret.tfvars.json     # must be replaced / destroy が出たら apply しない
tofu apply -var-file=env/dev.tfvars.json -var-file=env/dev.secret.tfvars.json
JSON_FILE=env/dev.tfvars.json ./entry-dns.sh -a
ansible-playbook -i generated/dev/inventory.ini ansible-playbook.yaml -e nodeapp_env=dev
```

## 7. 未対応・要確認

- オフライン配置(ビルド済みの tar を作って、ネットの無い客先へ持ち込む)は未実装
- 客先用の秘密を別の git-crypt 鍵で分ける方式は未実装(Runbook 草案 14 章)
- LXC の削除コマンドは用意していない(手作業。データの退避を先に)
