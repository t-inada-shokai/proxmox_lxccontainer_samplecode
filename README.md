# Proxmox VE の LXC を OpenTofu + Ansible で作る(Qiita 連載のサンプルコード)

自宅の Proxmox VE クラスタで動かしているものから、ドメイン・IP アドレス・名前を置き換え、秘密の値を除いて公開しています。

> そのままでは動きません。各自の環境に合わせて、ドメイン・IP・VM ID・ノード名を書き換えてください。

## 置き換えた値

| 項目 | このリポジトリでの値 |
| --- | --- |
| LAN のドメイン | `example.home.arpa` |
| LAN のアドレス | `10.0.0.0/16`(ゲートウェイ `10.0.0.1`、PVE `10.0.1.2`、コンテナ `10.0.2.x`) |
| 組織名(CA) | `Example Org` |
| Proxmox のノード名 | `pve-com` |

## 構成

| ディレクトリ | 内容 | 記事 |
| --- | --- | --- |
| `scripts/` | 各リポジトリのルートに置く共通スクリプト(git-crypt の鍵の保存・unlock/lock、GPG の受信者確認、pass ストアの push、DNS 登録、データのバックアップ/リストア) | 第2〜3回 |
| `ct-gitea/` | Gitea + PostgreSQL(Docker Compose) | 第4回 |
| `ct-dns/` | PowerDNS(Recursor :53 + Authoritative :5300、ACME 用 TSIG) | 第5回 |
| `ct-ca/` | step-ca の私設 CA(ACME)。`pki/` はルート CA と中間 CA を作るスクリプト | 第6回 |
| `ct-mssqlserver/` | SQL Server 2025 を LXC で(ZFS データセット、レプリケーション) | 番外編1 |
| `ct-nodesv-template/` | Node.js アプリ用コンテナの雛形(`./nodeapp deploy dev` で配置、nginx + certbot) | 番外編2 |
| すべての `ct-*/main.tf` | bpg/proxmox プロバイダを `~> 0.125.2` に更新、`ignore_changes` に `start_on_boot` | 番外編4 |
| すべての `ct-*/main.tf` | `migrate = true` を追加(`node_name` を変えたとき、コンテナを作り直さずに移す) | 番外編5 |

※記事の番外編3は、ストレージのみの話でコードはありません。

各 `ct-*` ディレクトリは、実際には 1 つずつ別の Git リポジトリ(git-crypt で秘密の値を暗号化)として管理しています。

## 使い方(各 ct-* 共通)

1. `ct-xxx/` を別リポジトリとしてコピーし、`scripts/` の中身をそのルートに置く。
2. `10_repository.json.example` を `10_repository.json` にコピーし、リポジトリ名と GPG 鍵 ID を書く。
3. `git-crypt init` のあと、`.gitattributes` を先にコミットしてから秘密のファイルを追加する。
4. `*.example` を参考に秘密のファイルを作る。
   - `01_apitoken.secret.auto.tfvars.json`(Proxmox の API トークン)
   - `ct-mssqlserver/02_account.secret.auto.tfvars.json`(SQL Server のアカウント)
   - `ct-nodesv-template/env/dev.secret.tfvars.json`(環境ごとの API トークン)
5. `00_common.auto.tfvars.json` と `10_terraform.auto.tfvars.json` を自分の環境に合わせる。
6. `tofu init && tofu apply` のあと `ansible-playbook` を実行する(手順は各記事)。

## 変数ファイルの約束

- OpenTofu は、同じ変数が複数の `*.auto.tfvars.json` にあると、後のファイルが変数全体を置き換えます(dict はマージされません)。
- Ansible の `vars_files` も同じで、後のファイルが dict 全体を上書きします。
- そのため **1 つの変数は 1 つのファイルにだけ書く** ようにしています(例: `ct-mssqlserver` の `service_settings` は秘密ファイル側、メモリ上限は別変数 `mssql_settings`)。

## 動作環境

- Proxmox VE 9、OpenTofu + bpg/proxmox プロバイダ(`~> 0.125.2`)、Ansible(ansible.builtin のみ)
- 秘密の管理: GPG、pass、git-crypt

## ライセンス

MIT License
