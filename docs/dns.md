# DNS VM: split-horizon DNS + Traefik

The `dns` VM (Alpine Linux, `10.10.10.33`) runs **AdGuard Home** for local DNS
and **Traefik** for local TLS termination and routing. It is provisioned by
Terraform, configured by Ansible (`ansible/dns.yml`), and runs the compose stack
in `docker/dns/` on the VM.

## Architecture

```
LAN client ──DNS──▶ AdGuard Home (10.10.10.33:53)
                     ├─ *.home.rehacek.dev → 10.10.10.33   (rewrite)
                     └─ everything else → 1.1.1.1 / 9.9.9.9
LAN client ──HTTPS──▶ Traefik (10.10.10.33:443)
                     ├─ immich.home.rehacek.dev → 10.10.10.31:2283  (Immich)
                     ├─ files.home.rehacek.dev  → 10.10.10.31:8080  (FileBrowser)
                     └─ adguard.home.rehacek.dev → AdGuard Home :3000
```

- **Split horizon:** local names resolve to `10.10.10.33` (Traefik) and local
  traffic goes directly there. It does **not** go through Cloudflare DNS. Remote
  (public) traffic for future services can use normal Cloudflare records; local
  clients still get the internal IP.
- **Local-only names:** `*.home.rehacek.dev` is served only by AdGuard. No public
  DNS records are needed for `home.rehacek.dev`.
- **TLS:** Traefik requests a wildcard certificate for `home.rehacek.dev` and
  `*.home.rehacek.dev` from Let's Encrypt using the **Cloudflare DNS-01**
  challenge. The certificate is stored in the `traefik-acme` Docker volume.
- **AdGuard:** runs as DNS on `:53`, admin UI on `:3000`. Its config is rendered
  by Ansible to `/opt/dns-data/adguard/conf/AdGuardHome.yaml` (outside the CD
  rsync target). It uses `1.1.1.1`/`9.9.9.9` upstream, not itself. The DNS VM's
  own `/etc/resolv.conf` uses public resolvers so a broken AdGuard config cannot
  take the VM's DNS down.
- **Traefik backends** use the cloud-storage address `10.10.10.31`
  (`cloud_storage.network.ip` in `config/infra.yaml`); the routers are in
  `docker/dns/traefik/dynamic.yml`. The local domain `home.rehacek.dev` is
  `dns.domain` in `config/infra.yaml` for AdGuard; the matching Traefik routers
  and wildcard certificate in `docker/dns/traefik/` are static, so if you change
  `dns.domain`, update those files too.

## What you need from you (one-time)

### 1. A Cloudflare API token for `rehacek.dev`

Traefik needs to create and remove `_acme-challenge` TXT records in your
Cloudflare zone to obtain the wildcard certificate. **No public DNS records for
`home.rehacek.dev` are required**, and `home.rehacek.dev` can stay unproxied /
local-only. The zone `rehacek.dev` must already be active in Cloudflare.

Create the token:

1. Open the Cloudflare dashboard (`https://dash.cloudflare.com/`) and log in.
2. Go to **My Profile → API Tokens** (top-right account menu).
3. Click **Create Token**.
4. Choose the **Edit zone DNS** template (or **Create Custom Token**).
5. **Permissions:**
   - `Zone` → `DNS` → `Edit`
   - `Zone` → `Zone` → `Read`
6. **Zone Resources:** `Include` → `Specific zone` → `rehacek.dev`.
   (Do not limit it to `home.rehacek.dev`; Cloudflare applies permissions per
   zone. A `*.rehacek.dev`-only filter is not available.)
7. Optionally restrict **Client IP Address Filtering** to your network and your
   GitHub Actions egress if you want; leave empty if unsure.
8. **Continue to summary → Create Token.** Copy the token value. It is shown once.

Store it as a GitHub repository secret named **`CF_DNS_API_TOKEN`**:

```bash
gh secret set CF_DNS_API_TOKEN --repo fofola1/homelab_devops --app actions --body 'PASTE_TOKEN_HERE'
```

The CD workflow passes it to Traefik as `CLOUDFLARE_DNS_API_TOKEN` (Traefik's Cloudflare provider name); the GitHub secret is `CF_DNS_API_TOKEN`. It is **not** written
to the VM in plaintext other than in the generated `.env` in the deployment
directory on the DNS VM (mode `0600`) and in Traefik's environment. Revoke it in
Cloudflare at any time; redeploy after creating a new one.

### 2. AdGuard Home admin password

Add a strong password as the GitHub repository secret **`ADGUARD_ADMIN_PASSWORD`**:

```bash
gh secret set ADGUARD_ADMIN_PASSWORD --repo fofola1/homelab_devops --app actions --body 'PASTE_PASSWORD_HERE'
```

The admin user is `admin`. Log in at `https://adguard.home.rehacek.dev` or
`http://10.10.10.33:3000`. Ansible renders the bcrypt hash into AdGuard's config
on every run; the plaintext is not stored in the repository. (You asked for the
password `FafA1149` for now; it is set as the secret, not committed. Change it
later with `gh secret set` and re-run the Ansible stage.)

### 3. LAN DNS: point clients at AdGuard

AdGuard only helps clients that use it as their DNS server. **Change your
router's DHCP DNS setting** to hand out `10.10.10.33`, or set DNS on individual
clients.

1. Open your router admin page (often `http://10.10.10.1`, or `10.10.10.1:8000`
   / `:8443`). Log in.
2. Find **DHCP** → **LAN** → **DNS server(s)** (some routers call it
   **Network → DHCP & DNS → DHCP Options / DNS**).
3. Set the primary DNS server to `10.10.10.33`. You can leave a secondary as
   `10.10.10.1` (your router) or `1.1.1.1`, but order `10.10.10.33` first.
4. Save/apply.
5. Clients renew their DHCP lease (or reconnect Wi-Fi / reboot). Static-IP
   clients must set DNS `10.10.10.33` manually.
6. **Avoid a DNS loop:** AdGuard's upstream is `1.1.1.1`/`9.9.9.9`, not your
   router. If your router has its own upstream DNS setting, don't point it back
   at `10.10.10.33`.

The Proxmox host and VMs can keep their current DNS; this change is for LAN
clients.

### 4. Let's Encrypt email (optional)

`dns.acme_email` in `config/infra.yaml` (default `admin@rehacek.dev`) receives
expiry notices. Let's Encrypt certificate issuance does not require a DNS record
at that address. Change it and re-run the Docker stage.

### 5. Access model

The DNS VM uses the same access model as the other VMs. `admin` and `deployer`
are created; `alpine` is locked; root SSH is disabled; root console password is
`VM_ROOT_PASSWORD_HASH`. SSH is key-only.

## Verify

From a LAN client using `10.10.10.33` as DNS:

```bash
nslookup immich.home.rehacek.dev 10.10.10.33
nslookup files.home.rehacek.dev 10.10.10.33
curl -v https://immich.home.rehacek.dev
curl -v https://files.home.rehacek.dev
curl -v https://adguard.home.rehacek.dev
```

On the DNS VM (`ssh admin@10.10.10.33`, or `ssh deployer@...`):

```bash
cd /opt/dns
docker compose ps
docker compose logs --tail=100 traefik
docker compose logs --tail=100 adguardhome
```

A Traefik ACME error means `CF_DNS_API_TOKEN` is missing/invalid or the token
lacks `Zone:DNS:Edit` on `rehacek.dev`. An `NXDOMAIN` for
`*.home.rehacek.dev` means clients are not using `10.10.10.33` as DNS, or the
AdGuard rewrite is disabled.

## Future public services (not implemented yet; design)

The current PR only implements **local split-horizon**. The following is the
planned shape for services that must also work remotely. Local access stays
direct; Cloudflare is only the **public** path, not the local one.

**Recommended: Cloudflare Tunnel.** No public IP and no port forwarding.

1. Create a Cloudflare Tunnel (`https://one.dash.cloudflare.com/` → **Networks →
   Tunnels → Create**) or `cloudflared tunnel create`. Copy the tunnel token.
2. Run `cloudflared` on the DNS VM (or anywhere inside the network) with the
   tunnel token. Point the tunnel's origin at `https://10.10.10.33:443` (Traefik)
   with the origin server name matching the public hostname, or `http://10.10.10.33:80`.
   Disable TLS verification toward the origin only if the origin certificate
   name doesn't match; prefer issuing a cert that covers the public name.
3. Add a public DNS record in Cloudflare for `app.rehacek.dev` (CNAME to the
   tunnel, `<UUID>.cfargotunnel.com`, proxied) **or** let the tunnel add it.
4. Add a Traefik router for `app.rehacek.dev` in `docker/dns/traefik/dynamic.yml`
   pointing at the service. Traefik can get a certificate for `app.rehacek.dev`
   via the same Cloudflare DNS-01 token; the tunnel can also pass TLS through.
5. **Local split horizon:** add an AdGuard rewrite `app.rehacek.dev → 10.10.10.33`
   so local clients skip Cloudflare entirely. Remote clients resolve
   `app.rehacek.dev` to Cloudflare and go through the tunnel.
6. Keep local-only services (`*.home.rehacek.dev`) unproxied and not tunneled.

You would need, at that point, a **Cloudflare Tunnel token**, a **public
hostname** under `rehacek.dev`, and confirmation whether Traefik or Cloudflare
terminates TLS.

## Secrets reference

| Secret | Used for |
| --- | --- |
| `CF_DNS_API_TOKEN` | Traefik Let's Encrypt DNS-01 via Cloudflare. |
| `ADGUARD_ADMIN_PASSWORD` | AdGuard Home admin login; rendered as bcrypt. |
| `CLOUD_STORAGE_DEPLOY_SSH_KEY` | Reused to access the DNS VM (same key injected by Terraform). |
| `VM_ROOT_PASSWORD_HASH` | Root console password on the DNS VM. |

Settings in `config/infra.yaml` (`dns` block): `id`, `name`, `datastore`,
`bootstrap_user`, `ip`, `cpu_cores`, `memory_mb`, `disk_gb`, `deploy.path`,
`data_path`, `domain`, `acme_email`.
