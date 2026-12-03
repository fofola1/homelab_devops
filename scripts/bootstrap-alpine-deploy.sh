#!/usr/bin/env bash
# Create the automation user on a new Alpine VM using its cloud-init account.
# The Proxmox SSH host key is pinned; the guest key is scanned through that
# authenticated jump host before either account is used.
#
# Usage: bootstrap-alpine-deploy.sh <guest-ip> <gateway> <label> <deploy-user> <bootstrap-user>
set -euo pipefail

if [[ $# -ne 5 ]]; then
	echo "Usage: $0 <guest-ip> <gateway> <label> <deploy-user> <bootstrap-user>" >&2
	exit 2
fi

guest_ip=$1
gateway=$2
label=$3
deploy_user=$4
bootstrap_user=$5

[[ "${guest_ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || {
	echo "Invalid guest IPv4 address: ${guest_ip}" >&2
	exit 2
}
[[ "${gateway}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || {
	echo "Invalid gateway IPv4 address: ${gateway}" >&2
	exit 2
}
[[ "${deploy_user}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || {
	echo "Invalid deployment user name: ${deploy_user}" >&2
	exit 2
}
[[ "${bootstrap_user}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || {
	echo "Invalid bootstrap user name: ${bootstrap_user}" >&2
	exit 2
}
[[ -f "${CLOUD_STORAGE_DEPLOY_SSH_KEY_FILE:-}" ]] || {
	echo "CLOUD_STORAGE_DEPLOY_SSH_KEY_FILE is missing." >&2
	exit 1
}

bash "$(dirname -- "${BASH_SOURCE[0]}")/wait-for-proxmox-guest-key.sh" \
	"${guest_ip}" "${label}" 300

ssh_options=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes)
if ssh "${ssh_options[@]}" "${deploy_user}@${guest_ip}" 'sudo -n true' 2>/dev/null; then
	echo "${deploy_user} is already ready on ${label}."
	exit 0
fi

echo "Waiting up to 300s for cloud-init on ${label} at ${guest_ip}."
deadline=$((SECONDS + 300))
cloud_init_ready=false
while ((SECONDS < deadline)); do
	remaining=$((deadline - SECONDS))
	if timeout "${remaining}" ssh "${ssh_options[@]}" \
		"${bootstrap_user}@${guest_ip}" \
		'doas cloud-init status --wait >/dev/null 2>&1 || true' 2>/dev/null; then
		cloud_init_ready=true
		break
	fi
	remaining=$((deadline - SECONDS))
	((remaining > 0)) || break
	if ((remaining < 5)); then
		sleep "${remaining}"
	else
		sleep 5
	fi
done
if [[ "${cloud_init_ready}" != true ]]; then
	echo "Timed out waiting for ${bootstrap_user}@${guest_ip} or cloud-init." >&2
	exit 1
fi

echo "Bootstrapping ${deploy_user} on ${label}."
deploy_public_key=$(ssh-keygen -y -f "${CLOUD_STORAGE_DEPLOY_SSH_KEY_FILE}")
deploy_key_base64=$(printf '%s' "${deploy_public_key}" | base64 -w0)
bootstrap_script=$(cat <<EOF
set -e
printf 'nameserver ${gateway}\\nnameserver 1.1.1.1\\n' > /etc/resolv.conf
attempt=0
until timeout 25 apk add --no-cache --no-progress sudo; do
    attempt=\$((attempt + 1))
    if [ "\${attempt}" -ge 6 ]; then
        echo "apk add sudo failed after \${attempt} attempts" >&2
        exit 1
    fi
    echo "Waiting for the apk repositories before retry \${attempt}..." >&2
    sleep 5
done
addgroup ${deploy_user} 2>/dev/null || true
adduser -D -G ${deploy_user} -s /bin/ash ${deploy_user} 2>/dev/null || true
addgroup ${deploy_user} wheel 2>/dev/null || true
usermod -p '*' ${deploy_user}
install -d -m 0700 -o ${deploy_user} -g ${deploy_user} /home/${deploy_user}/.ssh
printf '%s' '${deploy_key_base64}' | base64 -d > /home/${deploy_user}/.ssh/authorized_keys
chown ${deploy_user}:${deploy_user} /home/${deploy_user}/.ssh/authorized_keys
chmod 0600 /home/${deploy_user}/.ssh/authorized_keys
printf '%s ALL=(ALL) NOPASSWD: ALL\\n' ${deploy_user} > /etc/sudoers.d/90-deploy
chmod 0440 /etc/sudoers.d/90-deploy
EOF
)
ssh "${ssh_options[@]}" "${bootstrap_user}@${guest_ip}" 'doas sh -s' <<< "${bootstrap_script}"

if ! ssh "${ssh_options[@]}" "${deploy_user}@${guest_ip}" 'sudo -n true'; then
	echo "The deploy account was not ready after bootstrap on ${label}." >&2
	exit 1
fi
echo "Bootstrapped ${deploy_user} on ${label}."
