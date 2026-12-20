# 値は nodeapp が -var-file で渡す(env/<環境>.tfvars.json と env/<環境>.secret.tfvars.json)。
# *.auto.tfvars.json にはしない(全環境の値が読まれてしまうため)。
# 手で実行する場合:
#   tofu workspace select <環境>
#   tofu plan -var-file=env/<環境>.tfvars.json -var-file=env/<環境>.secret.tfvars.json

# --- 共通値 ---
variable "pm_settings" {
  type = object({
    endpoint = string
    insecure = optional(bool, true)
  })
}

variable "pm_api_token" {
  type = string
  sensitive = true
}

# ノードのテンプレートがubuntu-24.04であるのは変更が必要かもしれない
variable "node_settings" {
  type = object({
    node_name = string
    datastore_id = optional(string, "local-zfs")
    template_file_id = optional(string, "local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst")
    ssh_public_key = optional(string)
  })
}

variable "backup_settings" {
  type = object({
    backup_outdir = optional(string, "/opt/lxc_mount_backup")
  })
}

# --- コンテナ固有の値(env/<環境>.tfvars.json で必ず指定する。defaultなし) ---
variable "lxc_settings" {
  type = object({
    vm_id = number
    hostname = string
    description = string
    pool_id = optional(string) # Proxmox のプール(PBS のジョブをプール単位で選ぶため)。プールは先に作っておく
    net = object({
      ip_address = string # "xx.xx.xx.xx/n" 形式のみ(dhcpは未対応)
      ip_dns = list(string)
      ip_gateway = optional(string)
      ip_domain = optional(string) # 省略時は null(DNSドメインを指定しない)
    })
  })

  validation {
    condition     = var.lxc_settings.vm_id >= 100
    error_message = "vm_id は 100 以上の整数を指定してください。"
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", var.lxc_settings.hostname))
    error_message = "hostname は英数字とハイフンのみで、先頭と末尾は英数字にしてください(63文字以内)。"
  }

  validation {
    condition     = var.lxc_settings.net.ip_address == "dhcp" || can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}$", var.lxc_settings.net.ip_address))
    error_message = "ip_address は \"x.x.x.x/n\" の形式で指定してください。"
  }

  validation {
    condition     = var.lxc_settings.net.ip_address != "dhcp"
    error_message = "ip_address に dhcp は使えません(未対応)。\"10.0.2.x/16\" の形式で指定してください。"
  }
}

# --- 性能設定(通常は既定値のまま) ---
variable "performance_settings" {
  type = object({
    memory_mb = optional(number, 512) # unit: MB
    cpu_cores = optional(number, 1)
    hdd_size = optional(number, 8) # unit: GB (ルートファイルシステム)
    data_size = optional(number, 1) # unit: GB (/var/data のボリューム)
    data_backup = optional(bool, true) # データボリュームをvzdumpの対象にする
    net_firewall = optional(bool, true)
  })
  default = {} # 全部省略してもよい
}

# --- Ansibleのみで使う値(OpenTofuでは使わない。未宣言キーの警告を避けるための宣言) ---
variable "service_settings" {
  type = any
  default = {}
}
