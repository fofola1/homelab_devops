# Deployment

The deployment pipeline is defined in `.github/workflows/deploy.yml` and has four stages:

1. **Terraform Plan** validates the Terraform configuration against the current state.
2. **Terraform Apply** restores the state, applies the plan and saves the state.
3. **Run Ansible (Cloud Storage)** installs Docker Engine on the new VM, creates the administrator account, loads the virtiofs kernel module, and prepares the shared storage mounts and the deployment directory.
4. **Deploy Cloud Storage Workloads** copies `docker/cloud-storage/` to the VM and runs `docker compose up`.

Terraform reads `config/infra.yaml` and the template profile selected by `cloud_storage.template` from `terraform/templates/<name>.yaml` with `yamldecode()`. The workflow does not parse either file; it only runs `terraform plan` and `terraform apply`. The image URL, file name, checksum, and checksum algorithm live only in the profile file, and `proxmox_virtual_environment_download_file` downloads and verifies the image on the Proxmox node.

## ZFS pool (host storage)

The interactive setup (`prepare-proxmox.sh`) creates the ZFS pool on the Proxmox host. The pool name is fixed (`tank`). Its drives and RAID level come from the committed `config/infra.yaml` (`proxmox.zfs.drives` and `proxmox.zfs.raid_level`; use `"none"` for a single drive without redundancy).

The script lists the configured drives in the final confirmation prompt and checks that they exist on the host before changing anything, because the drives are wiped. Edit `config/infra.yaml` first if the selection is wrong.

Leave `proxmox.zfs.drives` empty (or remove the key) on a single-disk server where Proxmox VE and the data share the same disk; the setup then skips the pool. The `/tank/immich` and `/tank/filebrowser` paths used by the workloads stay on the VM's own disk unless `cloud_storage.storage.virtiofs_shares` is enabled. Enabling it requires virtiofs devices on the VM and matching shares configured on the Proxmox host; neither is created by this repository yet.

Creation is idempotent: it checks `zpool status` first and only runs `zpool create` when the pool does not exist yet.

Growing the pool: add the new drive to the `drives` list in `config/infra.yaml` and rerun `./prepare-proxmox.sh`. The script detects an existing pool and, after the same confirmation, runs `zpool add -f tank <new-device>` for every configured drive that is not part of the pool yet, so the pool spans all the drives.

CI no longer creates the pool. If the pool is missing later, rerun `./prepare-proxmox.sh` from a machine that can reach the host.

## First-time setup

Run the interactive setup once from a machine that can reach Proxmox:

```bash
cp report-proxmox-state.conf.example report-proxmox-state.conf
./prepare-proxmox.sh
```

Before running it, put at least one administrator public key in `config/ssh/admin/` and fill in `config/infra.yaml` (`access.admin_user`, `access.deploy_user`, and the Cloud Storage VM settings).

The script asks you to review `config/infra.yaml` and `report-proxmox-state.conf` before it reads them. It then creates the administrator and deployment users, installs the administrator keys and host deployment key, creates the API token and ZFS pool, and writes credentials to `config/secrets.enc.yaml` encrypted with SOPS and age. It reads the VM root password from `VM_ROOT_PASSWORD` in `report-proxmox-state.conf` (or prompts once if unset), hashes it, and stores the hash in the encrypted file for VM console access. It offers to upload the age private key as the GitHub secret `SOPS_AGE_KEY`; back up the local key file before doing so. The setup verifies the deployment login and then disables root SSH and password authentication. The SSH connection is reused for the rest of the run. `report-proxmox-state.conf` is gitignored because it contains credentials; never commit it.

The two deployment keys are independent: `proxmox_deploy_ssh_key` is authorized for `access.deploy_user` on the host, and `cloud_storage_deploy_ssh_key` is injected into the VM by Terraform. Rotate them by editing the encrypted values with `sops config/secrets.enc.yaml`. Terraform injects the VM key into `cloud_storage.bootstrap_user` (the image's default user, which has passwordless `doas`); the CD pipeline uses that account to create `access.deploy_user`, install `sudo`, and authorize the key before Ansible takes over. The bootstrap step is skipped once the deployment user is reachable. Terraform also derives a bootstrap password from the VM key so cloud-init-created accounts are not locked by PAM-backed sshd; Ansible disables password auth once it takes over.

## Terraform state

State is stored in the S3 backend configured in `terraform/main.tf`, which points at a Cloudflare R2 bucket (S3-compatible API). The plan and apply jobs of the CD pipeline use that backend, so the state is read from and written to the bucket directly.

The bucket, state key, and endpoint are committed in `terraform/backend.hcl`; only the R2 access key pair is stored in GitHub secrets. The state is never mirrored to a git branch, because this repository is public.

The Terraform SOPS data source marks decrypted values sensitive in CLI output, but those values are still stored in state. The R2 bucket therefore contains all credentials from `config/secrets.enc.yaml`; restrict bucket access to the deployment identity and administrators, and never mirror the state into this public Git repository.

Terraform plans contain sensitive variable values, so the plan job encrypts `tfplan` with age (SOPS binary mode) to the age recipient in `.sops.yaml` and uploads only `tfplan.enc`. The apply job decrypts it with the `SOPS_AGE_KEY` secret and applies that exact plan; it never re-plans, and the plaintext plan exists only inside a runner.

### S3 state backend setup

The backend settings live in `terraform/backend.hcl`: bucket, state key, the Cloudflare R2 endpoint, and the S3 compatibility flags. None of them are credentials, so they are committed. Only the access key pair is secret: `terraform_s3_access_key_id` and `terraform_s3_secret_access_key` are stored in `config/secrets.enc.yaml`; the secret-loading action exports them as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` for Terraform.

Verify the backend locally before relying on it:

```bash
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
terraform -chdir=terraform init -backend-config=backend.hcl
terraform -chdir=terraform state list
```

The test initializes the backend the same way the pipeline does and lists the state. If it fails, no state is used.

## SSH host keys

`scripts/proxmox-known-hosts.sh` seeds `known_hosts` with the encrypted `proxmox_known_hosts` value and appends freshly scanned keys. A rotated Proxmox host key therefore does not block a deployment.

The `proxmox_host_key_fingerprint` value in `config/secrets.enc.yaml` pins the host key fingerprint to the output of:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

The deployment then fails when none of the discovered keys match the pinned fingerprint.

## SSH access

Root SSH is disabled on the Proxmox host and on the VM. Use `access.admin_user` with the committed keys for interactive access, or the deployment account for automation. The Proxmox console/noVNC with the root password is the break-glass path.

The host deployment account has no sudo; the privileged host work (ZFS pool, SDN ACL) runs during setup. The VM deployment account has passwordless sudo and the Docker group, which Ansible uses for provisioning.

During the SOPS rollout, keep the old GitHub secrets until the encrypted file reaches `main` and a deployment succeeds. Then remove all legacy secrets and variables except `SOPS_AGE_KEY`; rotate any credential that has been exposed outside the encrypted file.

## VM networking

The cloud storage VM gets a static address, so cloud-init does not learn DNS from DHCP. Terraform therefore configures the gateway from `cloud_storage.network.gateway` in `config/infra.yaml` as the VM's DNS server. The Ansible playbook also writes `/etc/resolv.conf` with the gateway plus `1.1.1.1`, bounds the Alpine package manager timeouts, and updates the cache with a bounded command. A broken DNS or egress path now fails in minutes with the actual package output instead of hanging.

## Recovering from a failed apply

- **ZFS pool creation failed:** check that `proxmox.zfs.drives` in `config/infra.yaml` lists whole disk devices and that the host was reachable during setup. The pool is created by `./prepare-proxmox.sh`; rerun it before deploying.
- **Host key verification failed:** verify `proxmox_known_hosts` and `proxmox_host_key_fingerprint` in `config/secrets.enc.yaml`; update them with SOPS after a legitimate host-key rotation. The Proxmox address comes from `config/infra.yaml`.
- **`Failed to update the package cache`:** check the network diagnostics that the Ansible job prints before the package tasks. If the VM cannot reach its gateway, fix the gateway from `cloud_storage.network.gateway` in `config/infra.yaml`; if the configured resolver does not answer, the playbook falls back to `1.1.1.1`.
- **Permission check failed (`/sdn/zones/localnetwork/vmbr0`, `SDN.Use`):** the SDN ACL is created during setup. Re-run `./prepare-proxmox.sh` from a machine that can reach the host.
- **Locked out of SSH:** root SSH is disabled by design. Use the Proxmox console/noVNC with the root password, or log in as `access.admin_user` with the committed keys. To restore access, reinstall a key for the administrator account from the console.
- **VM already exists:** import the existing VM into the state manually before applying again.

## Monitoring LXC

An unprivileged Debian LXC container named `monitoring` runs Grafana, Prometheus, and Uptime Kuma in Docker. Settings live in the `monitoring` block of `config/infra.yaml`: `id`, `name`, `datastore`, `ip`, `cpu_cores`, `memory_mb`, `disk_gb`, `deploy.path`. It uses the cloud storage VM's subnet, gateway, CIDR, network bridge, and cloud image datastore. Docker inside unprivileged LXC needs `nesting`, which Terraform enables; `keyctl`/`fuse` would help but Proxmox restricts those feature flags to `root@pam`. Compose v2 is installed as a CLI plugin.

The CD Ansible stage installs Docker Engine and the Compose plugin, copies `docker/monitoring/` to `monitoring.deploy.path`, writes `.env` (`CLOUD_STORAGE_IP`, `GF_SECURITY_ADMIN_USER`, `GF_SECURITY_ADMIN_PASSWORD`), pulls images, and runs `docker compose up -d`. Reachable over SSH as `root` through the Proxmox jump host with the `CLOUD_STORAGE_DEPLOY_SSH_KEY` key. Ports: Grafana `3000`, Prometheus `9090`, Uptime Kuma `3001`.

Out of the box, no browser setup is needed:

- **Grafana** has a provisioned Prometheus datasource (`uid: prometheus`) and a `Homelab Monitoring` dashboard; admin credentials are `GF_SECURITY_ADMIN_USER`/`GF_SECURITY_ADMIN_PASSWORD` (Ansible sets `monitoring_grafana_admin_password`, default `admin`). Login only; nothing else to configure.
- **Prometheus** scrapes itself and Uptime Kuma `/metrics`.
- **Uptime Kuma** is provisioned by a one-shot `kuma-setup` container (`docker/monitoring/kuma-setup.sh`, `kuma-monitors.sql`): it creates the SQLite schema, disables Kuma's own login, and seeds two `http` monitors checked every 60s — `Immich` (`http://<cloud_storage.network.ip>:2283/api/server/ping`) and `FileBrowser` (`http://<cloud_storage.network.ip>:8080/health`). Kuma re-exposes `monitor_status`, which Prometheus scrapes; Grafana shows it. Re-runs are idempotent (`INSERT OR IGNORE`).

## DNS VM

A standalone Alpine VM named `dns` runs AdGuard Home and Traefik for split-horizon DNS and local TLS. Settings live in the `dns` block of `config/infra.yaml`: `id`, `name`, `datastore`, `bootstrap_user`, `ip`, `cpu_cores`, `memory_mb`, `disk_gb`, `deploy.path`, `data_path`, `domain`, `acme_email`. It uses the cloud storage VM's subnet, gateway, CIDR, datastores, and bridge, is cloned from the same Alpine template as `cloud_storage`, and uses `1.1.1.1`/`9.9.9.9` as its own resolvers. The CD Ansible stage installs Docker Engine and Compose, hardens SSH, renders the AdGuard config to `dns.data_path`, and runs `ansible/dns.yml`; the Docker stage rsyncs `docker/dns/` to `dns.deploy.path`, writes `.env`, and runs `docker compose up -d`. Reachable through the same Proxmox SSH jump host with the `CLOUD_STORAGE_DEPLOY_SSH_KEY`. Ports: `53` (tcp/udp), `80`, `443`, `3000`.

Traefik uses the decrypted `cf_dns_api_token` value (Cloudflare DNS-01 for a wildcard `*.home.rehacek.dev` certificate); AdGuard uses `adguard_admin_password`. See [`docs/dns.md`](docs/dns.md). Inventory group: `dns_hosts`.

## Playground VM

A standalone scratch VM named `playground` is provisioned from a pre-existing Debian cloud template already on the Proxmox node (not the managed `cloud_storage` template). Settings live in the `playground` block of `config/infra.yaml`: `id`, `name`, `template_vm_id`, `ip`, `cpu_cores`, `memory_mb`, `disk_gb`; `template_vm_id` is the VMID of the Debian cloud template (default `9000`). It uses the cloud storage VM's subnet, gateway, CIDR, datastores, and network bridge. No shared storage is mounted.

The CD Ansible stage installs Docker Engine and the Compose v2 plugin on it, connecting as the Debian cloud-init account (`debian`, passwordless sudo) with the `CLOUD_STORAGE_DEPLOY_SSH_KEY` key injected by Terraform. The VM is reachable through the same Proxmox SSH jump host as the Cloud Storage VM. Nothing is deployed to it beyond Docker.
