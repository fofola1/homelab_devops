variable "proxmox_tls_insecure" {
  type    = bool
  default = true
}

variable "vm_name" {
  type    = string
  default = "cloud-storage"
}

variable "vm_cpu_cores" {
  type    = number
  default = 4
}

variable "vm_memory_mb" {
  type    = number
  default = 8192
}

variable "vm_disk_gb" {
  type    = number
  default = 64
}

variable "vm_network_bridge" {
  type    = string
  default = "vmbr0"
}
