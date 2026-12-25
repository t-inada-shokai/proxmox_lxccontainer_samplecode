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

# --- コンテナ固有の値(10_terraform.tfvars.json で必ず指定する。defaultなし) ---
variable "lxc_settings" {
  type = object({
    vm_id = number
    hostname = string
    description = string
    net = object({
      ip_address = string # "xx.xx.xx.xx/n" または "dhcp"
      ip_dns = list(string)
      ip_gateway = optional(string) # DHCPのときはnullを指定
      ip_domain = optional(string," ")
    })
  })
}

# --- 性能設定(通常は既定値のまま) ---
variable "performance_settings" {
  type = object({
    memory_mb = optional(number, 512) # unit: MB
    cpu_cores = optional(number, 1) # 0 = cores を設定しない(ホストの全 CPU)
    cpu_limit = optional(number, 0) # Proxmox の cpulimit。0 = 制限なし
    hdd_size = optional(number, 8) # unit: GB (ルートファイルシステム)
    data_size = optional(number, 1) # unit: GB (/var/data のボリューム)
    data_backup = optional(bool, true) # データボリュームをvzdumpの対象にする
    net_firewall = optional(bool, true)
  })
  default = {} # 全部省略してもよい
}

# --- データ用ボリュームを専用のZFSデータセットに置く(省略時は node_settings.datastore_id に置く) ---
# 指定すると、PVEホスト上に親データセットとProxmoxのストレージを作り、データ用ボリュームをその下に作る。
# 子のボリュームは親の recordsize などを引き継ぐ(既にあるファイルには効かない)。
variable "data_zfs_settings" {
  type = object({
    dataset     = string           # 例 "rpool/data-mssql"
    storage     = string           # 例 "local-zfs-db"
    recordsize  = optional(string) # null(省略)なら設定しない(上位から引き継ぐ)
    logbias     = optional(string)
    atime       = optional(string)
    compression = optional(string)
  })
  default = null
}

# --- ZFSレプリケーション(省略時はジョブを作らない) ---
# 指定すると、ジョブ <vm_id>-0 を作る。コンテナを作り直すときは、ジョブを外してから作り直し、あとで付け直す。
# data_zfs_settings も指定している場合は、送り先のノードにも同じデータセットとストレージを用意する。
variable "replication_settings" {
  type = object({
    target   = string                  # 送り先のノード 例 "pve-nas"
    schedule = optional(string, "*/15") # pvesr の既定と同じ
    rate     = optional(number)         # MB/s。null なら制限なし
  })
  default = null
}

# --- Ansibleのみで使う値(OpenTofuでは使わない。未宣言キーの警告を避けるための宣言) ---
variable "service_settings" {
  type = any
  default = {}
}

# --- SQL Server の設定(Ansible のみで使う。OpenTofu では使わない) ---
# service_settings は 02_account.secret.auto.tfvars.json にもあり、同じ変数を複数のファイルに書くと
# 後のファイルが全体を置き換えるため、この値は別の変数にしている。
variable "mssql_settings" {
  type    = any
  default = {}
}
