terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.125.2"
    }
    # inventory.ini / vars.yaml の生成に使用(これまでは暗黙に解決されていた)
    local = {
      source = "hashicorp/local"
    }
  }
}

# -----------------------------------------------------------------------------
# 接続設定
# エンドポイントは env/<環境>.tfvars.json
# APIトークンは env/<環境>.secret.tfvars.json(git-crypt)
# (または環境変数 TF_VAR_pm_api_token)で渡す
# 環境(dev、home-prod、客先名など)は OpenTofu の workspace で分ける。state は terraform.tfstate.d/<環境>/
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
  # 公開鍵: 変数で指定があればそれを、なければ ~/.ssh/id_ed25519.pub を使う。
  # (条件式は選ばれた側だけが評価されるので、変数で指定すれば鍵ファイルが無くてもよい)
  ssh_public_key = (
    var.node_settings.ssh_public_key != null && var.node_settings.ssh_public_key != ""
    ? var.node_settings.ssh_public_key
    : trimspace(file("~/.ssh/id_ed25519.pub"))
  )

  # ip_address は "x.x.x.x/n" 形式のみ(dhcp は variable.tf の validation で拒否する)
  target_host = split("/", var.lxc_settings.net.ip_address)[0]
}

resource "proxmox_virtual_environment_container" "lxc" {
  node_name     = var.node_settings.node_name
  migrate       = true # node_name を変えたとき、作り直さずに移す(停止時間あり)
  vm_id         = var.lxc_settings.vm_id
  description   = var.lxc_settings.description
  pool_id       = var.lxc_settings.pool_id
  unprivileged  = true
  start_on_boot = false
  started       = true

  cpu {
    cores = var.performance_settings.cpu_cores
  }

  memory {
    dedicated = var.performance_settings.memory_mb
    swap      = 512
  }

  features {
    nesting = true # Ubuntu 24.04 の systemd 用(Docker を動かす場合にも必要)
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

  # ボリューム2: データ用(管理ボリューム)。アプリのデータ(/var/data/<アプリ名>)を置く。
  # このコンテナ専用で、コンテナを削除するとボリュームも消える。
  # ZFSレプリケーション(pvesr)とvzdumpの対象になる。
  mount_point {
    volume    = var.node_settings.datastore_id
    path      = "/var/data"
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
        gateway = var.lxc_settings.net.ip_gateway
      }
    }

    dns {
      servers = var.lxc_settings.net.ip_dns
      domain = var.lxc_settings.net.ip_domain
    }
  }

  lifecycle {
    # true なら、コンテナの削除・作り直しを伴う変更が、エラーで止まる(発行履歴のDBの保護)。
    prevent_destroy = false

    # テンプレートの変更や、データボリュームの表記の差で、作り直しが計画されないようにする
    ignore_changes = [
      operating_system,
      start_on_boot, # Proxmox 側で有効にした自動起動を apply で戻さない(第0回の運用ルール)
      mount_point,
    ]
  }
}

# --- Ansible用の生成ファイル ---
resource "local_file" "inventory" {
  filename = "${path.module}/generated/${terraform.workspace}/inventory.ini"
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
  filename = "${path.module}/generated/${terraform.workspace}/vars.yaml"
  content = yamlencode({ container_ip = local.target_host })
  file_permission = "0644"
  directory_permission = "0755"
}
