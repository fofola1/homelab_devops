#!/usr/bin/env bash
# Install the committed Proxmox known_hosts entry and verify its pinned key.
#
# The host key itself is public and committed in config/ssh/known_hosts. Its
# SHA256 fingerprint is encrypted in config/secrets.enc.yaml and injected by
# the SOPS loader so a stale or edited entry fails closed.
#
# Usage: proxmox-known-hosts.sh <hostname> <output-file>
set -euo pipefail

if [[ $# -ne 2 ]]; then
	echo "Usage: $0 <hostname> <output-file>" >&2
	exit 2
fi

hostname=$1
output_file=$2
repository_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
known_hosts_source=${repository_root}/config/ssh/known_hosts
fingerprint=${PROXMOX_HOST_KEY_FINGERPRINT:-}

[[ -s "${known_hosts_source}" ]] || {
	echo "Committed known_hosts file is missing or empty: ${known_hosts_source}" >&2
	exit 1
}
[[ -n "${fingerprint}" ]] || {
	echo "PROXMOX_HOST_KEY_FINGERPRINT is not set by the SOPS loader." >&2
	exit 1
}

if ! awk -v hostname="${hostname}" '$1 == hostname {found = 1} END {exit !found}' "${known_hosts_source}"; then
	echo "No committed host key is pinned for ${hostname}." >&2
	exit 1
fi
if ! ssh-keygen -lf "${known_hosts_source}" | awk '{print $2}' | grep -qxF "${fingerprint}"; then
	echo "Committed host keys do not match the pinned fingerprint ${fingerprint}." >&2
	ssh-keygen -lf "${known_hosts_source}" >&2
	exit 1
fi

mkdir -p "$(dirname -- "${output_file}")"
install -m 0600 "${known_hosts_source}" "${output_file}"
echo "Installed the pinned Proxmox host key for ${hostname}."
