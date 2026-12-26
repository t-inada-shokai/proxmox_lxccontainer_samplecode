terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.125.2"
    }
  }
}

# -----------------------------------------------------------------------------
# 接続設定
# エンドポイントは 00_common.auto.tfvars.json
# APIトークンは 01_apitoken.auto.tfvars.json
# (または環境変数 TF_VAR_pm_api_token)で渡す
# -----------------------------------------------------------------------------
provider "proxmox" {
  endpoint  = var.pm_settings.endpoint
  api_token = var.pm_api_token
  insecure  = var.pm_settings.insecure
}

# -----------------------------------------------------------------------------
# コンテナ設定
# -----------------------------------------------------------------------------

locals {
  ssh_public_key = coalesce(var.node_settings.ssh_public_key, trimspace(file("~/.ssh/id_ed25519.pub")))
  is_dhcp = var.lxc_settings.net.ip_address == "dhcp"
  static_ip = local.is_dhcp ? null : split("/", var.lxc_settings.net.ip_address)[0]
  target_host = local.static_ip # DHCPで決まるIPを使うには、ここで coalesce(local.static_ip, <DHCPで決まったIP>) にする
  data_zfs = var.data_zfs_settings
  # 指定されたZFSのプロパティだけを集める
  data_zfs_props = local.data_zfs == null ? {} : {
    for k, v in {
      recordsize  = local.data_zfs.recordsize
      logbias     = local.data_zfs.logbias
      atime       = local.data_zfs.atime
      compression = local.data_zfs.compression
    } : k => v if v != null
  }
  data_datastore_id = local.data_zfs == null ? var.node_settings.datastore_id : local.data_zfs.storage
  replication = var.replication_settings
  # データセットとストレージを用意するノード(自分 + レプリケーションの送り先)
  data_zfs_nodes = distinct(concat(
    [var.node_settings.node_name],
    local.replication == null ? [] : [local.replication.target],
  ))
  # 各ノードで実行するデータセットの作成と設定
  data_zfs_cmd = local.data_zfs == null ? "" : join(" && ", concat(
    ["(zfs list -H '${local.data_zfs.dataset}' >/dev/null 2>&1 || zfs create '${local.data_zfs.dataset}')"],
    length(local.data_zfs_props) == 0 ? [] : [
      "zfs set ${join(" ", [for k, v in local.data_zfs_props : "${k}=${v}"])} '${local.data_zfs.dataset}'",
    ],
  ))
}

# -----------------------------------------------------------------------------
# データ用ボリュームの置き場所(data_zfs_settings を指定したコンテナだけ)
# -----------------------------------------------------------------------------
resource "terraform_data" "data_zfs" {
  count            = local.data_zfs == null ? 0 : 1
  triggers_replace = { settings = local.data_zfs, nodes = local.data_zfs_nodes }

  connection {
    type        = "ssh"
    host        = var.node_settings.node_name
    user        = "root"
    private_key = file("~/.ssh/id_ed25519")
  }

  provisioner "remote-exec" {
    inline = concat(
      ["set -e"],
      # クラスタ内の root の SSH で、各ノードにデータセットを作る
      [for n in local.data_zfs_nodes : n == var.node_settings.node_name ? local.data_zfs_cmd : "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@${n} \"${local.data_zfs_cmd}\""],
      [
        "grep -q '^zfspool: ${local.data_zfs.storage}$' /etc/pve/storage.cfg || pvesm add zfspool '${local.data_zfs.storage}' --pool '${local.data_zfs.dataset}' --content rootdir,images --sparse 1",
        "pvesm set '${local.data_zfs.storage}' --nodes '${join(",", local.data_zfs_nodes)}'",
      ],
      [for n in local.data_zfs_nodes : "echo '== ${n}' && ${n == var.node_settings.node_name ? "" : "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@${n} "}zfs get -H -o property,value,source recordsize,logbias,atime,compression '${local.data_zfs.dataset}'"],
    )
  }
}

resource "proxmox_virtual_environment_container" "lxc" {
  node_name     = var.node_settings.node_name
  migrate       = true # node_name を変えたとき、作り直さずに移す(停止時間あり)
  vm_id         = var.lxc_settings.vm_id
  description   = var.lxc_settings.description
  unprivileged  = true
  start_on_boot = false
  started       = true

  # SQL Server(SQLPAL)は CPU 0 が使えないと起動に失敗する。cores を指定すると、Proxmox が CPU を
  # 番号で割り当て(例: 2-3)、起動のたびに変わりうる(2026-12-21 の障害)。
  # このため cores は設定しない(cpu_cores = 0 で Proxmox の cores 設定を削除し、ホストの全 CPU を使える状態にする)。
  # 使う量は cpu_limit(Proxmox の cpulimit。CPU 何個分まで使うか)で抑える。bpg/proxmox 0.116.1 以降が必要。
  cpu {
    cores = var.performance_settings.cpu_cores
    limit = var.performance_settings.cpu_limit
  }

  memory {
    dedicated = var.performance_settings.memory_mb
    swap      = 512
  }

  features {
    nesting = true # Dockerをコンテナ内で動かすために必要
  }

  operating_system {
    template_file_id = var.node_settings.template_file_id
    type             = "ubuntu"
  }

  # ボリューム1: ルートファイルシステム
  disk {
    datastore_id = var.node_settings.datastore_id
    size         = var.performance_settings.hdd_size
  }

  # ボリューム2: データ用(管理ボリューム)。SQL Serverのデータ(/var/opt/mssql)を置く。
  # このコンテナ専用で、コンテナを削除するとボリュームも消える。
  # ZFSレプリケーション(pvesr)とvzdumpの対象になる。
  mount_point {
    volume    = local.data_datastore_id # var.node_settings.datastore_id
    path      = "/var/opt/mssql"
    size      = "${var.performance_settings.data_size}G"
    backup    = var.performance_settings.data_backup
    replicate = true
  }

  network_interface {
    name     = "veth0"
    bridge   = "vmbr0"
    firewall = var.performance_settings.net_firewall
  }

  initialization {
    hostname = var.lxc_settings.hostname

    user_account {
      keys = [local.ssh_public_key]
    }

    ip_config {
      ipv4 {
        address = var.lxc_settings.net.ip_address
        gateway = local.is_dhcp ? null : var.lxc_settings.net.ip_gateway
      }
    }

    dns {
      servers = var.lxc_settings.net.ip_dns
      domain = var.lxc_settings.net.ip_domain
    }
  }

  depends_on = [terraform_data.data_zfs]

  lifecycle {
    # ★ データ移行後に true へ変更する。
    # true の間は、コンテナの削除・作り直しを伴う変更が、エラーで止まる(SQL Serverのデータの保護)。
    prevent_destroy = true

    # import したstateに無い値や、データボリュームの表記の差で、作り直しが計画されないようにする
    ignore_changes = [
      operating_system,
      start_on_boot, # Proxmox 側で有効にした自動起動を apply で戻さない(第0回の運用ルール)
      unprivileged,
      initialization[0].user_account,
      mount_point,
    ]
  }
}

# -----------------------------------------------------------------------------
# ZFSレプリケーションのジョブ(replication_settings を指定したコンテナだけ)
# コンテナが作り直されると、これも作り直される。
# 順番は「ジョブを外す → コンテナを作り直す → ジョブを付け直す」になる。
# -----------------------------------------------------------------------------
resource "terraform_data" "replication" {
  count = local.replication == null ? 0 : 1
  input = {
    host     = var.node_settings.node_name
    job_id   = "${var.lxc_settings.vm_id}-0"
    target   = local.replication.target
    schedule = local.replication.schedule
    rate     = local.replication.rate
  }
  triggers_replace = [local.replication, proxmox_virtual_environment_container.lxc.id]

  connection {
    type        = "ssh"
    host        = self.input.host
    user        = "root"
    private_key = file("~/.ssh/id_ed25519")
  }

  # 作る(すでにあればそのまま使う)
  provisioner "remote-exec" {
    inline = [
      "pvesr read ${self.input.job_id} >/dev/null 2>&1 || pvesr create-local-job ${self.input.job_id} ${self.input.target} --schedule '${self.input.schedule}'${self.input.rate == null ? "" : " --rate ${self.input.rate}"}",
      "pvesr list | grep '^${self.input.job_id} '",
    ]
  }

  # 外す(送り先の複製も片付けるので、消えるまで最大5分待つ)
  provisioner "remote-exec" {
    when = destroy
    inline = [
      "if pvesr read ${self.input.job_id} >/dev/null 2>&1; then pvesr delete ${self.input.job_id}; fi",
      "for i in $(seq 1 60); do pvesr read ${self.input.job_id} >/dev/null 2>&1 || exit 0; sleep 5; done; echo 'ジョブが消えません' >&2; exit 1",
    ]
  }
}

# --- Ansible用の生成ファイル ---
resource "local_file" "inventory" {
  filename = "${path.module}/generated/inventory.ini"
  content = <<-EOT
    # OpenTofuが生成(手で編集しない)
    [target]
    ${local.target_host} ansible_user=root

    [target:vars]
    ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null'
    ansible_python_interpreter=/usr/bin/python3
  EOT
  file_permission = "0644"
  directory_permission = "0755"
}

resource "local_file" "ansible_vars" {
  filename = "${path.module}/generated/vars.yaml"
  content = yamlencode({ container_ip = local.target_host })
  file_permission = "0644"
  directory_permission = "0755"
}
