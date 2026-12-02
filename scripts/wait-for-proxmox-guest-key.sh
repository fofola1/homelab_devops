#!/usr/bin/env bash
# Wait up to five minutes for a guest's SSH host key, scanned through the
# already pinned Proxmox jump host, then add it to the runner known_hosts file.
# The guest key is ephemeral; the authenticated Proxmox host is the trusted
# path used to discover it.
#
# Usage: wait-for-proxmox-guest-key.sh <guest-ip> <label> [timeout-seconds]
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
	echo "Usage: $0 <guest-ip> <label> [timeout-seconds]" >&2
	exit 2
fi

guest_ip=$1
label=$2
timeout_seconds=${3:-300}
known_hosts_file=${HOME}/.ssh/known_hosts

[[ "${guest_ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || {
	echo "Invalid guest IPv4 address: ${guest_ip}" >&2
	exit 2
}
[[ -n "${PROXMOX_HOST:-}" && -n "${PROXMOX_DEPLOY_USER:-}" ]] || {
	echo "PROXMOX_HOST and PROXMOX_DEPLOY_USER must be set." >&2
	exit 1
}
[[ -s "${known_hosts_file}" ]] || {
	echo "Pinned Proxmox known_hosts file is missing: ${known_hosts_file}" >&2
	exit 1
}

ssh_options=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes)
deadline=$((SECONDS + timeout_seconds))
known_hosts=
while ((SECONDS < deadline)); do
	remaining=$((deadline - SECONDS))
	known_hosts=$(timeout "${remaining}" ssh "${ssh_options[@]}" \
		"${PROXMOX_DEPLOY_USER}@${PROXMOX_HOST}" \
		"ssh-keyscan -T 5 -H '${guest_ip}' 2>/dev/null" 2>/dev/null || true)
	if [[ -n "${known_hosts}" ]]; then
		printf '%s\n' "${known_hosts}" >> "${known_hosts_file}"
		sort -u -o "${known_hosts_file}" "${known_hosts_file}"
		echo "SSH host keys for ${label} at ${guest_ip} are ready."
		exit 0
	fi
	remaining=$((deadline - SECONDS))
	((remaining > 0)) || break
	if ((remaining < 5)); then
		sleep "${remaining}"
	else
		sleep 5
	fi
done

echo "Timed out after ${timeout_seconds}s waiting for SSH keys from ${label} at ${guest_ip}." >&2
exit 1
