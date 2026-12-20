# AI に渡す規約(Node.js アプリを ct-nodesv-* に載せるとき)

AI にアプリのコードを書かせるとき、次をプロンプトに貼る。書かれたコードは、リポジトリの `app/` に置き、`./nodeapp deploy <環境>` で載せる。

```
このアプリは社内の Node.js 実行基盤で動かします。次を守ってください。
- Node.js 26 で動くこと。app/ 直下に package.json と package-lock.json を置くこと。
  画面と API を分けたい場合は npm workspaces を使い、ルートの package.json に scripts をまとめること。
- `npm start` で起動すること。ビルドが必要なら scripts.build に書くこと(配置時に npm run build を実行する)。
- 待ち受けは環境変数 PORT と HOST を使うこと(例: app.listen(process.env.PORT, process.env.HOST))。ポート番号を固定しない。
- HTTPS は前段のリバースプロキシ(nginx)が行う。アプリは HTTP で待ち受けること。
- URL のルート(/)で動くこと。ホスト名を書き込まないこと(環境ごとに URL が変わる)。
- 画面(ビルド結果)も、同じ Node.js のサーバーから配信すること。
- 保存するファイル・SQLite などのデータは、環境変数 DATA_DIR のディレクトリにだけ書くこと。
  ソースのディレクトリには書かない(実行時は読み取り専用になる)。
- 秘密の値(パスワード、API キー)はコードに書かず、環境変数から読むこと。必要な変数名は .env.example に列挙すること。
- API に届かないときに、黙ってモックのデータで続けないこと(モックは開発時だけにする)。
- (任意)GET /healthz で 200 を返すこと。返す場合は app/nodeapp.json に {"healthPath": "/healthz"} と書く。
```

## 実行基盤が渡す環境変数

| 変数 | 値 |
| --- | --- |
| `PORT` | env の `service_settings.app.port`(既定 3000) |
| `HOST` | `127.0.0.1` |
| `DATA_DIR` | `/var/data/<アプリ名>`(データ用ボリューム。PBS とレプリケーションの対象) |
| `NODE_ENV` | `production` |
| `NODE_EXTRA_CA_CERTS` | システムの信頼ストア(私設 CA のルートを含む) |
| そのほか | `env/<環境>.app.secret.env` の内容 |

## app/nodeapp.json(任意)

```json
{ "healthPath": "/healthz" }
```

配置の最後に `http://127.0.0.1:<PORT><healthPath>` が 2xx/3xx を返すことを確認する。返さなければ、前のリリースに戻す。
