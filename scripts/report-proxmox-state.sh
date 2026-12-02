#!/usr/bin/env bash
# Build config/secrets.enc.yaml for the deployment pipeline.
#
# The script reads the Proxmox host, collects the values that the CD workflow,
# Terraform, and Ansible need, and writes them into a SOPS-encrypted file with
# the age recipient from .sops.yaml. Only SOPS_AGE_KEY is stored in GitHub.
#
# Values that describe the setup itself (node, addresses, users) live in
# config/infra.yaml; this script only handles credentials and host keys.
#
# Usage: report-proxmox-state.sh [ssh://]root@host[:port]
set -euo pipefail

connection=${1:-}
if [[ -z "${connection}" ]]; then
	read -r -p "SSH root connection: " connection
fi

ssh_target=${connection#ssh://}
ssh_options=()
if [[ "${connection}" == ssh://* && "${ssh_target}" =~ ^(.+):([0-9]+)$ ]]; then
	ssh_target=${BASH_REMATCH[1]}
	ssh_options=(-p "${BASH_REMATCH[2]}")
fi
ssh_root_options=("${ssh_options[@]}")
# Reuse the root connection opened by prepare-proxmox.sh, if it is still alive.
if [[ -n "${PREPARE_SSH_CONTROL_PATH:-}" ]]; then
	ssh_root_options+=(-o ControlMaster=auto -o "ControlPath=${PREPARE_SSH_CONTROL_PATH}" -o ControlPersist=3600)
fi

script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repository_root=$(cd -- "${script_directory}/.." && pwd)
infra_config_file="${repository_root}/config/infra.yaml"
secrets_file="${repository_root}/config/secrets.enc.yaml"
sops_config="${repository_root}/.sops.yaml"
report_config_file="${repository_root}/report-proxmox-state.conf"

die() {
	echo "$*" >&2
	exit 1
}

first_non_empty() {
	local value
	for value in "$@"; do
		if [[ -n "${value}" ]]; then
			printf '%s' "${value}"
			return
		fi
	done
}

yaml_value() {
	local name=$1
	local value=$2
	if [[ "${value}" == *$'\n'* ]]; then
		printf '%s: |\n' "${name}"
		printf '%s\n' "${value}" | sed 's/^/    /'
		return
	fi
	printf "%s: '%s'\n" "${name}" "${value//\'/\'\'}"
}

[[ -f "${infra_config_file}" ]] || die "Infrastructure configuration file not found: ${infra_config_file}"
[[ -f "${sops_config}" ]] || die "SOPS configuration not found: ${sops_config}"
command -v sops >/dev/null 2>&1 || die "sops is required to write ${secrets_file}. Install it from https://github.com/getsops/sops/releases."

age_key_file=${SOPS_AGE_KEY_FILE:-${HOME}/.config/sops/age/keys.txt}
[[ -f "${age_key_file}" ]] || die "age key not found: ${age_key_file}. Run ./prepare-proxmox.sh or age-keygen -o ${age_key_file}."
local_recipient=$(sed -n 's/^# public key: \(age1[a-z0-9]*\).*$/\1/p' "${age_key_file}" | head -n 1)
configured_recipient=$(sed -n 's/^[[:space:]]*-[[:space:]]*\(age1[a-z0-9]*\).*$/\1/p' "${sops_config}" | head -n 1)
[[ -n "${local_recipient}" ]] || die "Unable to read the public key from ${age_key_file}."
[[ -n "${configured_recipient}" ]] || die "No age recipient found in ${sops_config}."
[[ "${local_recipient}" == "${configured_recipient}" ]] || die \
	"${age_key_file} belongs to ${local_recipient}, but ${sops_config} encrypts to ${configured_recipient}. Put the matching key at ${age_key_file} or update .sops.yaml."

cloud_storage_image_datastore=$(sed -n 's/^[[:space:]]*image_datastore:[[:space:]]*"\([^"]*\)".*$/\1/p' "${infra_config_file}" | head -n 1)
[[ -n "${cloud_storage_image_datastore}" ]] || die "Unable to read cloud_storage.image_datastore from ${infra_config_file}."

remote_report=$(ssh "${ssh_root_options[@]}" "${ssh_target}" 'bash -s' <<'EOF'
set -euo pipefail
print_value() {
	printf '%s\t%s\n' "$1" "$(printf '%s' "$2" | base64 -w0)"
}
proxmox_hostname=$(hostname -f)
if command -v tailscale >/dev/null 2>&1; then
	tailscale_address=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
	if [[ -n "${tailscale_address}" ]]; then
		proxmox_hostname=${tailscale_address}
	fi
fi
print_value PROXMOX_HOST "${proxmox_hostname}"
print_value PROXMOX_NODE "$(hostname -s)"
print_value PROXMOX_VERSION "$(pveversion --verbose | head -n 1)"
print_value OS_RELEASE "$(. /etc/os-release && printf '%s %s' "$PRETTY_NAME" "$VERSION_ID")"
print_value CPU "$(lscpu | awk -F: '/Model name/ {gsub(/^ +/, "", $2); print $2; exit}')"
print_value CPU_CORES "$(nproc)"
print_value MEMORY_MB "$(awk '/MemTotal/ {printf "%.0f", $2 / 1024}' /proc/meminfo)"
print_value NETWORK_ADDRESSES "$(ip -brief address)"
print_value NETWORK_LINKS "$(ip -brief link)"
print_value WOL "$(for interface in /sys/class/net/*; do name=${interface##*/}; [[ "$name" == lo ]] && continue; printf '%s: ' "$name"; ethtool "$name" 2>/dev/null | awk -F: '/Wake-on/ {gsub(/^ +/, "", $2); print $2}'; done)"
print_value STORAGE "$(pvesm status)"
print_value VMS "$(qm list)"
print_value PROXMOX_KNOWN_HOSTS "$(ssh-keyscan -H "$(hostname -f)" "$(hostname -s)" 2>/dev/null | sort -u)"
EOF
)

declare -A values
while IFS=$'\t' read -r name encoded; do
	[[ -n "${name}" ]] || continue
	values["${name}"]=$(printf '%s' "${encoded}" | base64 -d)
done <<< "${remote_report}"

echo
echo "Proxmox current state"
for name in PROXMOX_HOST PROXMOX_NODE PROXMOX_VERSION OS_RELEASE CPU CPU_CORES MEMORY_MB NETWORK_ADDRESSES NETWORK_LINKS WOL STORAGE VMS; do
	printf '%-22s %s\n' "${name}:" "${values[${name}]:-}"
done

[[ -f "${report_config_file}" ]] || die "Configuration file not found: ${report_config_file}. Copy report-proxmox-state.conf.example to report-proxmox-state.conf and fill it in."
echo "Using configuration file: ${report_config_file}"

load_config_file() {
	local config_file=$1

	[[ -f "${config_file}" ]] || return 0
	# shellcheck disable=SC1090
	source "${config_file}"
}

load_config() {
	local exported_client_id=${TS_OAUTH_CLIENT_ID:-}
	local exported_client_secret=${TS_OAUTH_SECRET:-}
	local exported_s3_key_id=${TF_STATE_S3_KEY_ID:-}
	local exported_s3_key_secret=${TF_STATE_S3_KEY_SECRET:-}
	local exported_s3_secret=${TF_STATE_S3_SECRET:-}
	local exported_proxmox_deploy_key=${GITHUB_PROXMOX_DEPLOY_KEY_PATH:-}
	local exported_cloud_storage_deploy_key=${GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH:-}
	local exported_deploy_user=${PROXMOX_DEPLOY_USER:-}
	local exported_root_password_hash=${VM_ROOT_PASSWORD_HASH:-}
	local exported_cf_dns_api_token=${CF_DNS_API_TOKEN:-}
	local exported_adguard_admin_password=${ADGUARD_ADMIN_PASSWORD:-}
	local exported_host_key_fingerprint=${PROXMOX_HOST_KEY_FINGERPRINT:-}
	local example_client_id example_client_secret example_s3_key_id example_s3_key_secret example_s3_secret
	local example_proxmox_deploy_key example_cloud_storage_deploy_key

	# The example file is tracked and usually holds placeholders; the local file
	# overrides it. Reading both means values put in the example are not lost.
	load_config_file "${report_config_file}.example"
	example_client_id=${TS_OAUTH_CLIENT_ID:-}
	example_client_secret=${TS_OAUTH_SECRET:-}
	example_s3_key_id=${TF_STATE_S3_KEY_ID:-}
	example_s3_key_secret=${TF_STATE_S3_KEY_SECRET:-}
	example_s3_secret=${TF_STATE_S3_SECRET:-}
	example_proxmox_deploy_key=${GITHUB_PROXMOX_DEPLOY_KEY_PATH:-}
	example_cloud_storage_deploy_key=${GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH:-}
	load_config_file "${report_config_file}"

	TS_OAUTH_CLIENT_ID=$(first_non_empty "${TS_OAUTH_CLIENT_ID:-}" "${example_client_id}" "${exported_client_id}")
	TS_OAUTH_SECRET=$(first_non_empty "${TS_OAUTH_SECRET:-}" "${example_client_secret}" "${exported_client_secret}")
	TF_STATE_S3_KEY_ID=$(first_non_empty "${TF_STATE_S3_KEY_ID:-}" "${example_s3_key_id}" "${exported_s3_key_id}")
	TF_STATE_S3_KEY_SECRET=$(first_non_empty "${TF_STATE_S3_KEY_SECRET:-}" "${TF_STATE_S3_SECRET:-}" \
		"${exported_s3_key_secret}" "${exported_s3_secret}" "${example_s3_key_secret}" "${example_s3_secret}")
	unset TF_STATE_S3_SECRET
	GITHUB_PROXMOX_DEPLOY_KEY_PATH=$(first_non_empty "${exported_proxmox_deploy_key}" \
		"${GITHUB_PROXMOX_DEPLOY_KEY_PATH:-}" "${example_proxmox_deploy_key}")
	GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH=$(first_non_empty "${exported_cloud_storage_deploy_key}" \
		"${GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH:-}" "${example_cloud_storage_deploy_key}")
	PROXMOX_DEPLOY_USER=$(first_non_empty "${exported_deploy_user}" "${PROXMOX_DEPLOY_USER:-}" \
		"$(sed -n 's/^[[:space:]]*deploy_user:[[:space:]]*"\([^"]*\)".*$/\1/p' "${infra_config_file}" | head -n 1)")
	VM_ROOT_PASSWORD_HASH=$(first_non_empty "${exported_root_password_hash}" "${VM_ROOT_PASSWORD_HASH:-}")
	CF_DNS_API_TOKEN=$(first_non_empty "${exported_cf_dns_api_token}" "${CF_DNS_API_TOKEN:-}")
	ADGUARD_ADMIN_PASSWORD=$(first_non_empty "${exported_adguard_admin_password}" "${ADGUARD_ADMIN_PASSWORD:-}")
	PROXMOX_HOST_KEY_FINGERPRINT=$(first_non_empty "${exported_host_key_fingerprint}" \
		"${PROXMOX_HOST_KEY_FINGERPRINT:-}" \
		"$(printf '%s\n' "${values[PROXMOX_KNOWN_HOSTS]:-}" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | head -n 1)")
}

print_effective_config() {
	echo
	echo "Effective configuration"
	printf '%-34s %s\n' \
		"PROXMOX_HOST" "${values[PROXMOX_HOST]:-}" \
		"PROXMOX_DEPLOY_USER" "${PROXMOX_DEPLOY_USER:-}" \
		"VM_ROOT_PASSWORD_HASH" "${VM_ROOT_PASSWORD_HASH:+provided}" \
		"TS_OAUTH_CLIENT_ID" "${TS_OAUTH_CLIENT_ID:-}" \
		"TS_OAUTH_SECRET" "${TS_OAUTH_SECRET:+provided}" \
		"GITHUB_PROXMOX_DEPLOY_KEY_PATH" "${GITHUB_PROXMOX_DEPLOY_KEY_PATH:-}" \
		"GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH" "${GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH:-}" \
		"PVE_API_TOKEN_ID" "${PVE_API_TOKEN_ID:+provided by prepare-proxmox.sh}" \
		"PVE_API_TOKEN_SECRET" "${PVE_API_TOKEN_SECRET:+provided by prepare-proxmox.sh}" \
		"CF_DNS_API_TOKEN" "${CF_DNS_API_TOKEN:+provided}" \
		"ADGUARD_ADMIN_PASSWORD" "${ADGUARD_ADMIN_PASSWORD:+provided}" \
		"TF_STATE_S3_KEY_ID" "${TF_STATE_S3_KEY_ID:+provided}" \
		"TF_STATE_S3_KEY_SECRET" "${TF_STATE_S3_KEY_SECRET:+provided}"
}

require_value() {
	local name=$1
	[[ -n "${!name:-}" ]] || die "${name} is required. Add it to ${report_config_file}."
}

prepare_deploy_key_file() {
	local requested_path=$1
	local default_name=$2
	local key_file=${requested_path}

	[[ -n "${key_file}" ]] || die "Set a key path (or 'generate') for ${default_name} in ${report_config_file}."

	if [[ "${key_file}" == generate ]]; then
		if [[ -z "${temporary_ssh_key_directory:-}" ]]; then
			temporary_ssh_key_directory=$(mktemp --directory)
		fi
		key_file=${temporary_ssh_key_directory}/${default_name}
		ssh-keygen -q -t ed25519 -N '' -C "onprem ${default_name}" -f "${key_file}" || {
			rm -rf "${temporary_ssh_key_directory}"
			die "Unable to generate ${default_name}."
		}
	elif [[ ! -f "${key_file}" ]]; then
		die "SSH key file not found: ${key_file}"
	fi

	key_file=$(cd -- "$(dirname -- "${key_file}")" && pwd)/$(basename -- "${key_file}")
	printf '%s' "${key_file}"
}

temporary_ssh_key_directory=
temporary_secrets_files=()
temporary_known_hosts_file=
temporary_candidate_file=
cleanup_temporary_ssh_key() {
	if [[ -n "${temporary_ssh_key_directory}" ]]; then
		rm -rf "${temporary_ssh_key_directory}"
	fi
	if [[ ${#temporary_secrets_files[@]} -gt 0 ]]; then
		rm --force "${temporary_secrets_files[@]}"
	fi
	if [[ -n "${temporary_known_hosts_file}" ]]; then
		rm --force "${temporary_known_hosts_file}"
	fi
	if [[ -n "${temporary_candidate_file}" ]]; then
		rm --force "${temporary_candidate_file}"
	fi
}
trap cleanup_temporary_ssh_key EXIT

load_config
print_effective_config

read -r -p "Write ${secrets_file} from this configuration? [y/N]: " write_answer
[[ "${write_answer}" =~ ^[Yy]$ ]] || exit 0
load_config
echo "Reloaded ${report_config_file}." >&2
print_effective_config

require_value TS_OAUTH_CLIENT_ID
require_value TS_OAUTH_SECRET
require_value TF_STATE_S3_KEY_ID
require_value TF_STATE_S3_KEY_SECRET
require_value PROXMOX_HOST_KEY_FINGERPRINT
require_value PVE_API_TOKEN_ID
require_value PVE_API_TOKEN_SECRET
require_value VM_ROOT_PASSWORD_HASH
require_value CF_DNS_API_TOKEN
require_value ADGUARD_ADMIN_PASSWORD

for name in PROXMOX_HOST PROXMOX_NODE; do
	[[ -n "${values[${name}]:-}" ]] || die "Unable to discover ${name} from the Proxmox host."
done
[[ -n "${values[PROXMOX_KNOWN_HOSTS]:-}" ]] || die "Unable to discover the Proxmox SSH host keys."

configured_host=$(sed -n 's/^[[:space:]]*host:[[:space:]]*"\([^"]*\)".*$/\1/p' "${infra_config_file}" | head -n 1)
[[ -n "${configured_host}" ]] || die "Set proxmox.host in ${infra_config_file}."
if [[ "${configured_host}" != "${values[PROXMOX_HOST]}" ]]; then
	echo "Warning: config/infra.yaml has proxmox.host ${configured_host}, but the host reports ${values[PROXMOX_HOST]}." >&2
	echo "Update config/infra.yaml if the address changed." >&2
fi

mkdir -p "${repository_root}/config/ssh"
temporary_known_hosts_file=$(mktemp "${repository_root}/config/ssh/.known_hosts.XXXXXX")
temporary_candidate_file=$(mktemp)
while IFS= read -r host_key; do
	read -r _ key_type key_data _ <<< "${host_key}"
	[[ -n "${key_type:-}" && -n "${key_data:-}" ]] || continue
	printf '%s %s %s\n' "${configured_host}" "${key_type}" "${key_data}" > "${temporary_candidate_file}"
	key_fingerprint=$(ssh-keygen -lf "${temporary_candidate_file}" 2>/dev/null | awk '{print $2}')
	if [[ "${key_fingerprint}" == "${PROXMOX_HOST_KEY_FINGERPRINT}" ]]; then
		cat "${temporary_candidate_file}" >> "${temporary_known_hosts_file}"
	fi
done <<< "${values[PROXMOX_KNOWN_HOSTS]}"
if [[ ! -s "${temporary_known_hosts_file}" ]]; then
	die "No Proxmox SSH key matches pinned fingerprint ${PROXMOX_HOST_KEY_FINGERPRINT}."
fi
sort -u -o "${temporary_known_hosts_file}" "${temporary_known_hosts_file}"
chmod 0644 "${temporary_known_hosts_file}"
mv -- "${temporary_known_hosts_file}" "${repository_root}/config/ssh/known_hosts"
temporary_known_hosts_file=
echo "Updated config/ssh/known_hosts with the pinned Proxmox key."

proxmox_deploy_key_file=$(prepare_deploy_key_file "${GITHUB_PROXMOX_DEPLOY_KEY_PATH}" "proxmox_deploy")
cloud_storage_deploy_key_file=$(prepare_deploy_key_file "${GITHUB_CLOUD_STORAGE_DEPLOY_KEY_PATH}" "cloud_storage_deploy")
proxmox_deploy_public_key=$(ssh-keygen -y -f "${proxmox_deploy_key_file}")
cloud_storage_deploy_public_key=$(ssh-keygen -y -f "${cloud_storage_deploy_key_file}")

ssh_host_only=${ssh_target#*@}
if ! ssh "${ssh_options[@]}" -i "${proxmox_deploy_key_file}" -o IdentitiesOnly=yes \
	-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
	-o "User=${PROXMOX_DEPLOY_USER}" "${ssh_host_only}" true; then
	die "Unable to authenticate to ${PROXMOX_DEPLOY_USER}@${ssh_host_only} with the deployment key. Run ./prepare-proxmox.sh first."
fi
echo "Verified the deployment key for ${PROXMOX_DEPLOY_USER} on ${ssh_host_only}."

storage_query_command="pvesh get /storage/${cloud_storage_image_datastore} --output-format json"
# shellcheck disable=SC2029
image_content=$(ssh "${ssh_root_options[@]}" "${ssh_target}" "${storage_query_command}" |
	sed -n 's/.*"content"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
[[ -n "${image_content}" ]] || die "Unable to read content types for Proxmox storage ${cloud_storage_image_datastore}."
if [[ ",${image_content}," != *,import,* ]]; then
	storage_content_command="pvesm set ${cloud_storage_image_datastore} --content ${image_content},import"
	# shellcheck disable=SC2029
	ssh "${ssh_root_options[@]}" "${ssh_target}" "${storage_content_command}"
	echo "Enabled image import on storage ${cloud_storage_image_datastore}."
fi

umask 077
plaintext_secrets_file=$(mktemp "${repository_root}/config/.secrets.enc.yaml.plain.XXXXXX")
encrypted_secrets_file=$(mktemp "${repository_root}/config/.secrets.enc.yaml.enc.XXXXXX")
temporary_secrets_files=("${plaintext_secrets_file}" "${encrypted_secrets_file}")
{
	yaml_value proxmox_api_token_id "${PVE_API_TOKEN_ID}"
	yaml_value proxmox_api_token_secret "${PVE_API_TOKEN_SECRET}"
	yaml_value proxmox_deploy_ssh_key "$(cat "${proxmox_deploy_key_file}")"
	yaml_value proxmox_deploy_ssh_public_key "${proxmox_deploy_public_key}"
	yaml_value proxmox_host_key_fingerprint "${PROXMOX_HOST_KEY_FINGERPRINT}"
	yaml_value cloud_storage_deploy_ssh_key "$(cat "${cloud_storage_deploy_key_file}")"
	yaml_value cloud_storage_deploy_ssh_public_key "${cloud_storage_deploy_public_key}"
	yaml_value vm_root_password_hash "${VM_ROOT_PASSWORD_HASH}"
	yaml_value tailscale_oauth_client_id "${TS_OAUTH_CLIENT_ID}"
	yaml_value tailscale_oauth_secret "${TS_OAUTH_SECRET}"
	yaml_value terraform_s3_access_key_id "${TF_STATE_S3_KEY_ID}"
	yaml_value terraform_s3_secret_access_key "${TF_STATE_S3_KEY_SECRET}"
	yaml_value cf_dns_api_token "${CF_DNS_API_TOKEN}"
	yaml_value adguard_admin_password "${ADGUARD_ADMIN_PASSWORD}"
} > "${plaintext_secrets_file}"

if ! sops --config /dev/null --encrypt --input-type yaml --output-type yaml \
	--age "${configured_recipient}" "${plaintext_secrets_file}" > "${encrypted_secrets_file}"; then
	die "SOPS encryption failed; the existing ${secrets_file} was left unchanged."
fi
if ! grep -q '^sops:' "${encrypted_secrets_file}"; then
	die "SOPS did not write encryption metadata; the existing ${secrets_file} was left unchanged."
fi
mv -- "${encrypted_secrets_file}" "${secrets_file}"
rm --force "${plaintext_secrets_file}"
temporary_secrets_files=()

echo "Wrote ${secrets_file}."
echo "Commit the file (it is safe to commit): git add config/secrets.enc.yaml"

read -r -p "Upload SOPS_AGE_KEY to GitHub with gh? [y/N]: " publish_answer
if [[ "${publish_answer}" =~ ^[Yy]$ ]]; then
	command -v gh >/dev/null || die "gh CLI is required."
	read -r -p "GitHub repository (e.g. fofola1/homelab_devops): " repository_input
	[[ -n "${repository_input}" ]] || die "Repository is required."
	repository=${repository_input#https://github.com/}
	repository=${repository#http://github.com/}
	repository=${repository%/}
	repository=${repository%.git}
	if [[ "${repository}" != */* ]]; then
		repository="$(gh api user --jq .login)/${repository}"
	fi
	[[ "${repository}" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || die "Repository must be a GitHub URL, OWNER/REPO, or repository name."
	gh secret set SOPS_AGE_KEY --repo "${repository}" --app actions < "${age_key_file}"
	echo "Uploaded SOPS_AGE_KEY to ${repository}."
	echo "Keep ${age_key_file} safe: losing it means re-encrypting every SOPS file."
fi
