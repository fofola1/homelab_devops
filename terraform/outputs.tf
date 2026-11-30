output "cloud_storage_host_ip" {
  value = local.vm_ipv4_address
}

output "cloud_storage_host_name" {
  value = var.vm_name
}

output "monitoring_host_ip" {
  value = local.monitoring_ipv4
}

output "monitoring_host_name" {
  value = local.monitoring_name
}

output "playground_host_ip" {
  value = local.playground_ipv4
}

output "playground_host_name" {
  value = local.playground_name
}

output "dns_host_ip" {
  value = local.dns_ipv4
}

output "dns_host_name" {
  value = local.dns_name
}
