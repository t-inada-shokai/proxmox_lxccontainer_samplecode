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
