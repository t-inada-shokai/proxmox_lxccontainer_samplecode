#!/usr/bin/env python3
"""10_terraform.auto.tfvars.json から値を読む(pki/ のスクリプト用)

  ./tfvars.py <キー> [既定値]    例: ./tfvars.py lxc_settings.net.ip_address
  ./tfvars.py --issue-list       service_settings.ca.pki.issue を「名前<TAB>SAN<TAB>SAN...」で出力

- キーはドット区切り。値が無ければ既定値(省略時は空)を出力する。
- 値が配列なら1行に1要素、真偽値は true/false、オブジェクトはJSONで出力する。
- ファイルの場所は、環境変数 TFVARS_FILE で変えられる(既定: ../10_terraform.auto.tfvars.json)。
  ファイルが無い場合も、既定値を出力して正常終了する。
"""
import json
import os
import sys

here = os.path.dirname(os.path.abspath(__file__))
path = os.environ.get("TFVARS_FILE", os.path.join(here, "..", "10_terraform.auto.tfvars.json"))

try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except FileNotFoundError:
    data = {}
except json.JSONDecodeError as e:
    sys.exit(f"エラー: {path} がJSONとして読めません: {e}")


def lookup(key):
    cur = data
    for part in key.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def show(value):
    if isinstance(value, bool):
        print("true" if value else "false")
    elif isinstance(value, list):
        for v in value:
            print(v)
    elif isinstance(value, dict):
        print(json.dumps(value, ensure_ascii=False))
    else:
        print(value)


args = sys.argv[1:]
if not args or args[0] in ("-h", "--help"):
    print(__doc__)
    sys.exit(0 if args else 1)

if args[0] == "--issue-list":
    for item in lookup("service_settings.ca.pki.issue") or []:
        name = item.get("name")
        sans = item.get("sans") or []
        if not name or not sans:
            sys.exit(f"エラー: pki.issue の要素には name と sans(1つ以上)が必要です: {item}")
        print("\t".join([name] + [str(s) for s in sans]))
    sys.exit(0)

value = lookup(args[0])
if value is None or value == "" or value == []:
    if len(args) > 1:
        print(args[1])
else:
    show(value)
