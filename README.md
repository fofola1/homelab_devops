# onprem DevOps Stack

Terraform provisions a cloud image template and a cloud storage VM on Proxmox, Ansible installs Docker Engine on the VM, and GitHub Actions deploys the compose stack in `docker/`. The stack currently runs Immich for the photo library and FileBrowser Quantum as the file manager; add your own services to `docker/cloud-storage/compose.yml`.

## Repository layout

| Path | Purpose |
| --- | --- |
| `.github/workflows/` | CI validation and the CD deployment pipeline. |
| `terraform/` | Proxmox provider, template profile, VM definition. |
| `ansible/` | Playbooks and inventory that configure the Cloud Storage VM, the DNS VM, the Playground VM, and the monitoring LXC. |
| `docker/` | `docker/cloud-storage/` compose stack copied to the cloud-storage VM; `docker/dns/` (AdGuard Home + Traefik) on the DNS VM; `docker/monitoring/` is a second stack on the monitoring LXC. |
| `config/` | Committed infrastructure configuration and administrator public keys (Proxmox node, ZFS pool, Cloud Storage VM, access accounts). |
| `scripts/` | Terraform-state, known-hosts, and Proxmox setup helpers. |
| `docs/deployment.md` | Setup, state, networking, and troubleshooting details. |
| `report-proxmox-state.conf.example` | Template for the local setup configuration. |

## How the pipelines work

- **CI - Validate** runs on pushes and pull requests to `main` and `dev` and checks Terraform formatting/validation, `config/infra.yaml` against `config/infra.schema.json`, GitHub workflow syntax with actionlint, Ansible lint, compose file validity, the repository layout, and shell scripts with shellcheck.
- **CD - Deploy to Proxmox** runs on pushes to `main` or manually with `workflow_dispatch`. The `force_deploy` input deploys every stage even when change detection finds nothing. The default development branch is `dev`, so day-to-day deployments are started manually from it.

The CD pipeline detects changes, then runs Terraform plan/apply and one Ansible-driven deployment job. The deploy job configures the VMs and uses Ansible's Docker Compose module to deploy all compose stacks; changing Ansible or Docker files triggers the same job. Terraform and deployment jobs join Tailscale with the tagged runner identity, and the deploy job verifies the committed Proxmox SSH host key before using the node as a jump host. The VMs never need to be reachable from the public internet.

## Access model

SSH access is key-only and split by role. Root is reserved for console access.

| Account | Where | Access |
| --- | --- | --- |
| `root` | Proxmox host and VMs | Console/noVNC only; SSH root login is disabled. Keep the password offline. |
| `admin` (from `access.admin_user`) | Proxmox host and VMs | Human administrator. Multiple public keys from `config/ssh/admin/`, full sudo. |
| `deployer` (from `access.deploy_user`) | Proxmox host | Automation. One key from `PROXMOX_DEPLOY_SSH_KEY`, no sudo, TCP forwarding allowed (`PermitOpen any`), no TTY. |
| `deployer` (from `access.deploy_user`) | Cloud Storage VM | Automation. One key from `CLOUD_STORAGE_DEPLOY_SSH_KEY`, passwordless sudo and Docker group for provisioning. |

Administrator public keys are committed because they are not secrets. Private keys stay on your machines. The two automation keys are separate, so rotating one never affects the other or your own access.

## ZFS pool

The interactive setup (`prepare-proxmox.sh`) creates the ZFS pool on the Proxmox host. The pool name is fixed (`tank`). Its drives and RAID level come from the committed `config/infra.yaml` (`proxmox.zfs.drives` and `proxmox.zfs.raid_level`; use `"none"` for a single drive without redundancy).

The script lists the configured drives in the final confirmation prompt and checks that they exist on the host before changing anything, because the drives are wiped. Edit `config/infra.yaml` first if the selection is wrong.

Leave `proxmox.zfs.drives` empty (or remove the key) on a single-disk server where Proxmox VE and the data share the same disk; the setup then skips the pool.

Creation is idempotent: it checks `zpool status` first and only runs `zpool create` when the pool does not exist yet.

Growing the pool: add the new drive to the `drives` list in `config/infra.yaml` and rerun `./prepare-proxmox.sh`. The script detects an existing pool and, after the same confirmation, runs `zpool add -f tank <new-device>` for every configured drive that is not part of the pool yet, so the pool spans all the drives. No Ansible or CD step does this; the setup script is the only place that touches the pool.

CI no longer creates the pool. If the pool is missing later, rerun `./prepare-proxmox.sh` from a machine that can reach the host.

## First-time setup

Prerequisites: a Proxmox host reachable over SSH as root (password or existing key), an authenticated `gh` CLI, at least one administrator public key in `config/ssh/admin/`, and a Tailscale OAuth client that can create `tag:proxmox-ci` nodes.

```bash
cp report-proxmox-state.conf.example report-proxmox-state.conf
./prepare-proxmox.sh
```

The setup script asks you to review `config/infra.yaml` and `report-proxmox-state.conf` before it reads them. It then creates the administrator and deployment users, installs their keys, creates the API token and ZFS pool, and writes the credentials to `config/secrets.enc.yaml` encrypted with SOPS and age. It reads the VM root password from `VM_ROOT_PASSWORD` in `report-proxmox-state.conf` (or prompts once if unset), hashes it, and stores the hash in the encrypted file for VM console access. Back up the age key; the setup can upload it to GitHub as `SOPS_AGE_KEY`. It verifies the deployment login and then disables root SSH and password authentication. `report-proxmox-state.conf` is gitignored because it contains credentials; never commit it. See [`docs/deployment.md`](docs/deployment.md) for the full walkthrough and recovery steps.

## Configuration

The Proxmox node, ZFS pool, Cloud Storage VM, and access accounts live in the committed [`config/infra.yaml`](config/infra.yaml). CI validates the file against [`config/infra.schema.json`](config/infra.schema.json), so a missing key or a wrong value type fails the pull request before it reaches a deployment:

```yaml
access:
  admin_user: "admin"
  admin_authorized_keys_dir: "config/ssh/admin"
  deploy_user: "deployer"

proxmox:
  node: "nas"
  host: "100.119.238.101"
  zfs:
    raid_level: "raidz1"
    drives:
      - "/dev/sdc"
      - "/dev/sdd"
      - "/dev/sde"

cloud_storage:
  bootstrap_user: "alpine"
  id: 120
  datastore: "local-lvm"
  image_datastore: "local"
  network:
    ip: "10.10.10.31"
    cidr: 24
    gateway: "10.10.10.1"
  deploy:
    path: "/opt/docker"

dns:
  id: 123
  name: "dns"
  datastore: "local-lvm"
  bootstrap_user: "alpine"
  ip: "10.10.10.33"
  cpu_cores: 2
  memory_mb: 1024
  disk_gb: 8
  deploy:
    path: "/opt/dns"
  data_path: "/opt/dns-data"
  domain: "home.rehacek.dev"
  acme_email: "admin@rehacek.dev"
```

## Secrets

Every credential lives in [`config/secrets.enc.yaml`](config/secrets.enc.yaml), a SOPS file encrypted with the age recipient in [`.sops.yaml`](.sops.yaml). The only GitHub secret is `SOPS_AGE_KEY`, the age private key that decrypts it.

| Location | Contents |
| --- | --- |
| `config/infra.yaml` | Non-secret infrastructure values (node, addresses, VM sizes, access users), validated against `config/infra.schema.json`. |
| `config/ssh/known_hosts` | Committed public Proxmox host key, pinned by its encrypted fingerprint. |
| `config/secrets.enc.yaml` | Proxmox API token, deployment SSH keys, pinned host-key fingerprint, root password hash, Tailscale OAuth client, R2 access keys, Cloudflare token, AdGuard password. |
| `.sops.yaml` | The age public recipient. Committed. |
| `SOPS_AGE_KEY` (GitHub secret) | The age private key. Never committed. |

`./prepare-proxmox.sh` creates the age key at `~/.config/sops/age/keys.txt` when it is missing, and `scripts/report-proxmox-state.sh` writes `config/secrets.enc.yaml` from `report-proxmox-state.conf` and offers to upload `SOPS_AGE_KEY` as the repository secret. The one-time migration workflow has run and committed the encrypted file; it is removed after that migration. Keep the legacy GitHub secrets until the encrypted file reaches `main` and a deployment succeeds, then remove them. Back the age key file up: losing it means re-encrypting every SOPS file.

The `terraform-plan`, `terraform-apply`, and unified `deploy` jobs start with the `.github/actions/load-secrets` composite action, which decrypts the file, masks the values, exports them as environment variables, writes the SSH keys to the runner and starts `ssh-agent`. Terraform also reads the same file with the `carlpett/sops` provider, and the Ansible playbooks read it with the `community.sops.sops` lookup, so the values are never copied into workflow YAML.

To edit a secret:

```bash
sops config/secrets.enc.yaml    # decrypts to $EDITOR, re-encrypts on save
git add config/secrets.enc.yaml
```

The setup reads `VM_ROOT_PASSWORD` from `report-proxmox-state.conf` (or prompts once when it is unset) and stores its hash as `vm_root_password_hash`, which sets the root password on the Cloud Storage VM for console break-glass.

The administrator public keys are committed under `config/ssh/admin/` (one or more `*.pub` files). They are public by design; private keys must never be committed.

## VM templates

The first CD run downloads the selected cloud image with the Proxmox provider (`proxmox_virtual_environment_download_file`) and creates a reusable template through Terraform. The cloud storage VM is then cloned from that managed template, so a clean Proxmox installation does not require a pre-existing template.

Template profiles live in `terraform/templates/` and each `.yaml` file holds the image URL, file name, checksum, and Proxmox VM ID for that image. The profile used by the deployment is selected with the `cloud_storage.template` value in `config/infra.yaml` (default `alpine-324`), which holds the profile file name without the `.yaml` suffix (for example `alpine-324`). Terraform reads both files with `yamldecode()`, so no workflow step parses them.

To add or switch a template:

1. Add `terraform/templates/<name>.yaml` with the image URL, file name, checksum, algorithm, name, and VM ID.
2. Set `cloud_storage.template` in `config/infra.yaml` to `<name>`.

Terraform downloads and verifies the selected image, then plans and applies the VM from it, so adding or changing a template only touches the new profile file and `config/infra.yaml`. VM address, ID, storage, gateway, deployment settings, and the Proxmox host address remain in `config/infra.yaml`.

Changing the `cloud_storage.template` value in `config/infra.yaml` requires a manual workflow run (`workflow_dispatch`) to trigger a deployment.

The Alpine image is not stored in the Git repository. A cloud image is a large binary artifact, and GitHub rejects normal files above 100 MB. Git LFS or a GitHub Release asset could store it, but both add another artifact dependency and the release asset would still need to be uploaded before the first deployment. The template profile uses a verified direct mirror URL instead. Terraform imports it as a `raw` disk, which is required by LVM-thin storage.

## Cloud storage VM

The cloud storage VM is named `cloud-storage` and runs on the template selected via `config/infra.yaml` (`cloud_storage.template`). It gets the static address from `config/infra.yaml`. Cloud-init puts the VM deployment key on `cloud_storage.bootstrap_user` (the image's default user, which has passwordless `doas`); the CD pipeline uses it to create the `access.deploy_user` account, install `sudo`, and authorize the key. Ansible creates the `access.admin_user` account with the committed administrator keys, disables root and password SSH, installs Docker Engine and the Compose plugin, and prepares the storage paths:

- `/tank/immich` for the Immich library.
- `/tank/filebrowser` for the FileBrowser Quantum file manager.

By default those paths live on the VM's own disk. Set `cloud_storage.storage.virtiofs_shares: true` in `config/infra.yaml` to mount them from Proxmox over virtiofs; that requires virtiofs devices on the VM and matching shares configured on the host first.

The compose stack in `docker/cloud-storage/compose.yml` starts Immich (port `2283`) and FileBrowser Quantum (port `8080`), both reading from those mounts.

When other VMs access the same pool through virtiofs later, keep an eye on file ownership: the same pool mounted from multiple VMs can end up with conflicting UIDs and cause permission errors.

## DNS VM (split-horizon DNS + Traefik)

A separate Alpine VM named `dns` runs **AdGuard Home** (DNS) and **Traefik** (local TLS termination and routing). Settings live in the `dns` block of [`config/infra.yaml`](config/infra.yaml); the stack is in `docker/dns/`. See [`docs/dns.md`](docs/dns.md) for the full setup, the Cloudflare token, the router change, and future public services.

### Split-horizon result

- **Local network:** point LAN clients at `10.10.10.33` as their DNS server. AdGuard rewrites `home.rehacek.dev` and `*.home.rehacek.dev` to `10.10.10.33`; everything else is forwarded to public resolvers. Local clients then go **directly** to Traefik, not through Cloudflare DNS.
- `https://immich.home.rehacek.dev` → Traefik → cloud-storage `10.10.10.31:2283` (Immich).
- `https://files.home.rehacek.dev` → Traefik → cloud-storage `10.10.10.31:8080` (FileBrowser).
- `https://adguard.home.rehacek.dev` → Traefik → AdGuard Home admin UI (also reachable at `http://10.10.10.33:3000`).
- These `*.home.rehacek.dev` names are **local only**; no public DNS records are needed.
- **Future public services:** publish a normal Cloudflare DNS name for remote access and add a local AdGuard rewrite to `10.10.10.33`. Remote users hit Cloudflare; local users hit Traefik directly. The recommended public path is **Cloudflare Tunnel** to Traefik; nothing local needs port forwarding.
- **TLS:** Traefik requests a wildcard certificate for `home.rehacek.dev` / `*.home.rehacek.dev` from Let's Encrypt using **Cloudflare DNS-01**. AdGuard provides plain DNS on `:53`; Traefik terminates TLS on `:80`/`:443`.

### What you need from you (one-time)

1. **Cloudflare API token** for `rehacek.dev` (see `docs/dns.md`). Store it as `cf_dns_api_token` in `config/secrets.enc.yaml` using `sops config/secrets.enc.yaml`.
2. **AdGuard admin password.** Store it as `adguard_admin_password` in the same encrypted file. Never put either value in a GitHub secret or unencrypted file in the repository.
3. **LAN DNS:** point your router/DHCP server at `10.10.10.33`, or set DNS on clients manually. See `docs/dns.md`.
4. Optional: change `dns.acme_email` in `config/infra.yaml` to your email for Let's Encrypt notices.

## Rotating SSH keys

- **Administrator:** add a new `.pub` file to `config/ssh/admin/`, rerun `./prepare-proxmox.sh` to install it on the host, and rerun the Ansible stage to install it on the VM. Verify the new login, then remove the old file. Multiple keys are supported and the playbook keeps the VM authorized keys in sync with the directory.
- **Deployment:** generate a new key, authorize it for the deployment user, update `proxmox_deploy_ssh_key` or `cloud_storage_deploy_ssh_key` in `config/secrets.enc.yaml` with `sops config/secrets.enc.yaml`, then commit the encrypted file. The two targets are independent, so rotating one never locks you out of the other.
- **Recovery:** root SSH is disabled. Use the Proxmox console/noVNC with the root password, or the administrator account, to restore access.

## Terraform state

State lives in the S3 backend (Cloudflare R2) configured in `terraform/backend.hcl`; both Terraform jobs initialize it with `terraform init -backend-config=backend.hcl`. The state is never mirrored to a git branch, because this repository is public.

The plan job writes `tfplan`, encrypts it with age to the recipient in `.sops.yaml` using SOPS, and uploads only `tfplan.enc` as a short-lived artifact. The apply job downloads it, decrypts it with `SOPS_AGE_KEY`, and runs `terraform apply` on exactly that plan, so the reviewed plan is the plan that is applied and no plaintext plan ever leaves the runner.

Terraform's SOPS data source marks its values sensitive in CLI output, but decrypted values are still stored in state. The R2 bucket therefore contains the credentials in `config/secrets.enc.yaml` as Terraform state data; restrict R2 access to the deployment identity and administrators, and never mirror the state into this public Git repository.

## Local validation

```bash
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false && terraform -chdir=terraform validate
ansible-lint ansible/
docker compose -f docker/cloud-storage/compose.yml config --quiet
bash scripts/validate-layout.sh
shellcheck scripts/*.sh prepare-proxmox.sh prepare-proxmox-remote.sh
```

## Troubleshooting

- **Host key verification failed:** the workflow verifies the committed `config/ssh/known_hosts` entry against the encrypted fingerprint. Rerun `./prepare-proxmox.sh` after a legitimate host-key rotation, then commit the updated public host key.
- **Cannot SSH to the Proxmox host:** use the administrator account and the committed keys. Root SSH is intentionally disabled; use the console/noVNC with the root password for break-glass access.
- **Cannot SSH to the Cloud Storage VM:** use the administrator account or the deployment key from `CLOUD_STORAGE_DEPLOY_SSH_KEY`. The deployment user is `access.deploy_user`; `alpine` is only the temporary bootstrap account and is locked once Ansible runs. If bootstrap fails, check that `cloud_storage.bootstrap_user` matches the image user and that `apk add sudo` can reach the repositories.
- **Cloud-init reports `status: error`:** the CD pipeline waits for cloud-init but reports its status instead of failing; Ansible fixes DNS and packages itself and prints the detailed status. Check that output and verify `cloud_storage.network.gateway` in `config/infra.yaml` if packages still fail.
- **Failed to update the package cache:** the VM has a static address, so Terraform and Ansible configure DNS explicitly. Check the network diagnostics the Ansible job prints and verify the gateway from `cloud_storage.network.gateway` in `config/infra.yaml`.
- **VM already exists:** import the existing VM into the state before applying again.

More recovery notes are in [`docs/deployment.md`](docs/deployment.md).
