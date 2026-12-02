terraform {
  required_version = ">= 1.6.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.84.0"
    }
    sops = {
      source  = "carlpett/sops"
      version = "1.3.0"
    }
  }

  # The backend settings live in backend.hcl so local runs and CI initialize it
  # the same way: terraform init -backend-config=backend.hcl
  backend "s3" {}
}

provider "proxmox" {
  # The API token comes from PROXMOX_VE_API_TOKEN, because provider
  # configuration cannot read it from the SOPS data source.
  endpoint = "https://${local.cfg.proxmox.host}:8006/"
  insecure = var.proxmox_tls_insecure
}

# Decrypted at plan/apply time by the sops CLI, which is installed in both
# Terraform jobs. Values land in the state; the bucket is private.
data "sops_file" "secrets" {
  source_file = "${path.module}/../config/secrets.enc.yaml"
}

locals {
  cfg = yamldecode(file("${path.module}/../config/infra.yaml"))

  secrets = data.sops_file.secrets.data

  # The bootstrap account on every VM gets the deployment key; the password is
  # derived from the same key so cloud-init does not lock accounts that have a
  # PAM-backed sshd.
  vm_deploy_ssh_public_key = local.secrets["cloud_storage_deploy_ssh_public_key"]
  vm_deploy_password       = sha256(chomp(local.secrets["cloud_storage_deploy_ssh_key"]))

  # Cloud image profile selected by cloud_storage.template. Keeping the
  # profiles in YAML lets Terraform read the active one directly.
  template = yamldecode(file("${path.module}/templates/${local.cfg.cloud_storage.template}.yaml"))

  proxmox_node       = local.cfg.proxmox.node
  vm_id              = local.cfg.cloud_storage.id
  vm_datastore       = local.cfg.cloud_storage.datastore
  vm_image_datastore = local.cfg.cloud_storage.image_datastore
  vm_ipv4_address    = local.cfg.cloud_storage.network.ip
  vm_ipv4_cidr       = local.cfg.cloud_storage.network.cidr
  vm_ipv4_gateway    = local.cfg.cloud_storage.network.gateway
  deploy_user        = local.cfg.access.deploy_user
  bootstrap_user     = local.cfg.cloud_storage.bootstrap_user

  monitoring_id          = local.cfg.monitoring.id
  monitoring_name        = local.cfg.monitoring.name
  monitoring_datastore   = local.cfg.monitoring.datastore
  monitoring_ipv4        = local.cfg.monitoring.ip
  monitoring_cpu         = local.cfg.monitoring.cpu_cores
  monitoring_memory      = local.cfg.monitoring.memory_mb
  monitoring_disk_gb     = local.cfg.monitoring.disk_gb
  monitoring_deploy_path = local.cfg.monitoring.deploy.path

  admin_authorized_keys = [
    for key_file in fileset("${path.module}/../config/ssh/admin", "*.pub") :
    trimspace(file("${path.module}/../config/ssh/admin/${key_file}"))
  ]

  playground_id             = local.cfg.playground.id
  playground_name           = local.cfg.playground.name
  playground_ipv4           = local.cfg.playground.ip
  playground_cpu            = local.cfg.playground.cpu_cores
  playground_memory         = local.cfg.playground.memory_mb
  playground_disk_gb        = local.cfg.playground.disk_gb
  playground_template_vm_id = local.cfg.playground.template_vm_id
  playground_bootstrap_user = "debian"

  dns_id             = local.cfg.dns.id
  dns_name           = local.cfg.dns.name
  dns_datastore      = local.cfg.dns.datastore
  dns_ipv4           = local.cfg.dns.ip
  dns_cpu            = local.cfg.dns.cpu_cores
  dns_memory         = local.cfg.dns.memory_mb
  dns_disk_gb        = local.cfg.dns.disk_gb
  dns_bootstrap_user = local.cfg.dns.bootstrap_user
}

# Cloud image for the managed template. Downloading through the provider
# replaces the previous curl + upload step in the CD workflow.
resource "proxmox_virtual_environment_download_file" "cloud_template_image" {
  content_type        = "import"
  datastore_id        = local.vm_image_datastore
  node_name           = local.proxmox_node
  url                 = local.template.image_url
  file_name           = local.template.image_file_name
  checksum            = local.template.image_checksum
  checksum_algorithm  = local.template.image_checksum_algorithm
  overwrite_unmanaged = true
  upload_timeout      = 1800
}

resource "proxmox_virtual_environment_vm" "template" {
  name      = local.template.name
  node_name = local.proxmox_node
  vm_id     = local.template.vm_id
  started   = false
  template  = true

  cpu {
    cores = 2
  }

  memory {
    dedicated = 2048
  }

  disk {
    datastore_id = local.vm_datastore
    file_format  = "raw"
    import_from  = proxmox_virtual_environment_download_file.cloud_template_image.id
    interface    = "scsi0"
  }

  network_device {
    bridge = var.vm_network_bridge
  }

  initialization {
    datastore_id = local.vm_datastore
  }

  serial_device {
    device = "socket"
  }
}

# One-time re-bootstrap: cloud-init must run again to unlock the deploy account.
resource "terraform_data" "cloud_storage_rebootstrap" {
  input = "2026-11-27-unlock-deploy-account"
}

resource "proxmox_virtual_environment_vm" "cloud_storage" {
  name      = var.vm_name
  node_name = local.proxmox_node
  vm_id     = local.vm_id

  lifecycle {
    replace_triggered_by = [terraform_data.cloud_storage_rebootstrap]
  }

  clone {
    datastore_id = local.vm_datastore
    vm_id        = proxmox_virtual_environment_vm.template.vm_id
    full         = true
  }

  cpu {
    cores = var.vm_cpu_cores
  }

  memory {
    dedicated = var.vm_memory_mb
  }

  disk {
    datastore_id = local.vm_datastore
    interface    = "scsi0"
    size         = var.vm_disk_gb
  }

  network_device {
    bridge = var.vm_network_bridge
  }

  initialization {
    datastore_id = local.vm_datastore

    dns {
      servers = [local.vm_ipv4_gateway, "1.1.1.1"]
    }

    ip_config {
      ipv4 {
        address = "${local.vm_ipv4_address}/${local.vm_ipv4_cidr}"
        gateway = local.vm_ipv4_gateway
      }
    }

    # The image user has a working doas rule; Ansible bootstraps the deploy user from it.
    user_account {
      username = local.bootstrap_user
      keys     = [local.vm_deploy_ssh_public_key]
      password = local.vm_deploy_password
    }
  }
}

# Standalone scratch VM. Cloned from a pre-existing Debian cloud template on
# Proxmox (not the managed cloud_storage template); no shared storage. Ansible
# installs Docker.
resource "proxmox_virtual_environment_vm" "playground" {
  name      = local.playground_name
  node_name = local.proxmox_node
  vm_id     = local.playground_id

  clone {
    datastore_id = local.vm_datastore
    vm_id        = local.playground_template_vm_id
    full         = true
  }

  cpu {
    cores = local.playground_cpu
  }

  memory {
    dedicated = local.playground_memory
  }

  disk {
    datastore_id = local.vm_datastore
    interface    = "scsi0"
    size         = local.playground_disk_gb
  }

  network_device {
    bridge = var.vm_network_bridge
  }

  initialization {
    datastore_id = local.vm_datastore

    dns {
      servers = [local.vm_ipv4_gateway, "1.1.1.1"]
    }

    ip_config {
      ipv4 {
        address = "${local.playground_ipv4}/${local.vm_ipv4_cidr}"
        gateway = local.vm_ipv4_gateway
      }
    }

    # The image user has a working doas rule; Ansible bootstraps from it.
    user_account {
      username = local.playground_bootstrap_user
      keys     = [local.vm_deploy_ssh_public_key]
      password = local.vm_deploy_password
    }
  }
}

# Internal DNS and ingress VM: AdGuard Home plus Traefik on the same Alpine
# template as cloud_storage. It uses public resolvers itself so a broken
# AdGuard config cannot take the VM's own DNS down.
resource "proxmox_virtual_environment_vm" "dns" {
  name      = local.dns_name
  node_name = local.proxmox_node
  vm_id     = local.dns_id
  started   = true

  clone {
    datastore_id = local.dns_datastore
    vm_id        = proxmox_virtual_environment_vm.template.vm_id
    full         = true
  }

  cpu {
    cores = local.dns_cpu
  }

  memory {
    dedicated = local.dns_memory
  }

  disk {
    datastore_id = local.dns_datastore
    interface    = "scsi0"
    size         = local.dns_disk_gb
  }

  network_device {
    bridge = var.vm_network_bridge
  }

  initialization {
    datastore_id = local.dns_datastore

    dns {
      servers = ["1.1.1.1", "9.9.9.9"]
    }

    ip_config {
      ipv4 {
        address = "${local.dns_ipv4}/${local.vm_ipv4_cidr}"
        gateway = local.vm_ipv4_gateway
      }
    }

    # The image user has a working doas rule; Ansible bootstraps from it.
    user_account {
      username = local.dns_bootstrap_user
      keys     = [local.vm_deploy_ssh_public_key]
      password = local.vm_deploy_password
    }
  }
}

# Debian template for the unprivileged monitoring LXC.
resource "proxmox_virtual_environment_download_file" "lxc_template" {
  content_type = "vztmpl"
  datastore_id = local.vm_image_datastore
  node_name    = local.proxmox_node
  url          = "http://download.proxmox.com/images/system/debian-12-standard_12.12-1_amd64.tar.zst"
  file_name    = "debian-12-standard_12.12-1_amd64.tar.zst"
  overwrite    = true
}

# Unprivileged monitoring LXC: Grafana, Prometheus, and Uptime Kuma in Docker.
resource "proxmox_virtual_environment_container" "monitoring" {
  node_name     = local.proxmox_node
  vm_id         = local.monitoring_id
  unprivileged  = true
  started       = true
  start_on_boot = true

  # Docker inside an unprivileged LXC needs nested containers. keyctl/fuse
  # would help, but Proxmox restricts those feature flags to root@pam, so we
  # enable only nesting (allowed for the deploy API user); Docker still runs.
  features {
    nesting = true
  }

  operating_system {
    template_file_id = proxmox_virtual_environment_download_file.lxc_template.id
    type             = "debian"
  }

  cpu {
    cores = local.monitoring_cpu
  }

  memory {
    dedicated = local.monitoring_memory
    swap      = 0
  }

  disk {
    datastore_id = local.monitoring_datastore
    size         = local.monitoring_disk_gb
  }

  network_interface {
    name   = "eth0"
    bridge = var.vm_network_bridge
  }

  initialization {
    hostname = local.monitoring_name

    dns {
      servers = [local.vm_ipv4_gateway, "1.1.1.1"]
    }

    ip_config {
      ipv4 {
        address = "${local.monitoring_ipv4}/${local.vm_ipv4_cidr}"
        gateway = local.vm_ipv4_gateway
      }
    }

    # Root SSH key for provisioning; the CD pipeline uses the deploy key.
    user_account {
      keys = concat([local.vm_deploy_ssh_public_key], local.admin_authorized_keys)
    }
  }
}
