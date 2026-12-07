# Home Tailnet — Headscale on DGX Spark

Setup record / reproduction runbook. Built 2026-08-21. Not committed to git (contains
network details; see `.gitignore`). No passwords in this file — credentials live in
1Password / your head.

## Architecture

```
 Internet                          Home LAN (192.168.0.0/24)
 ────────                          ─────────────────────────
 Tailscale clients                 UniFi gateway (192.168.0.1)
   │                                 │  WAN: dynamic IP, Verizon Fios
   │ https://headscale.bwt.sh:443    │  DDNS lambda keeps home.bwt.sh current
   └────────────────────────────────►│  port forward TCP 443 ──► 192.168.0.240:443
                                     │
                                   DGX Spark "spark-7787" (192.168.0.240, wired, fixed IP)
                                     └─ headscale v0.29.3 (control plane only;
                                        tunnel traffic goes peer-to-peer/DERP)
```

- **DNS zone:** `bwt.sh`, Route53 hosted zone `Z0853384MYSHD5N1HMFE` (AWS profile `personal`)
- **`home.bwt.sh`** — A record, updated by the unifi-route53-ddns lambda (this repo) when the WAN IP changes
- **`headscale.bwt.sh`** — CNAME → `home.bwt.sh`, so headscale follows the DDNS record automatically
- **MagicDNS base domain:** `ts.bwt.sh` → nodes are `<name>.ts.bwt.sh` (resolvable only inside the tailnet)

## Node inventory (as of 2026-08-21)

| Node | Tailnet IP | Machine | Notes |
|---|---|---|---|
| `spark-7787` | 100.64.0.1 | DGX Spark, Ubuntu 24.04 arm64 | also the headscale server |
| `0000a-btracey` | 100.64.0.2 | work MacBook | |
| `iphone-brian` | 100.64.0.3 | iPhone | registered as `localhost`, renamed |
| `brians-mbp` | 100.64.0.4 | personal MacBook Pro (192.168.0.61) | tailscaled via Homebrew |

All nodes belong to headscale user `btrachey` (id 1).

## Reproduction steps

### 1. DNS / DDNS (already managed by this repo)

Terraform in this repo deploys the lambda + IAM; UniFi's custom dynamic DNS config
(gateway → Settings → Internet → WAN → Dynamic DNS) calls it to keep `home.bwt.sh`
current. The headscale CNAME was added out-of-band:

```sh
aws route53 change-resource-record-sets --profile personal \
  --hosted-zone-id Z0853384MYSHD5N1HMFE \
  --change-batch '{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{
    "Name":"headscale.bwt.sh","Type":"CNAME","TTL":300,
    "ResourceRecords":[{"Value":"home.bwt.sh"}]}}]}'
```

### 2. UniFi

- **Fixed IP** for the Spark's *wired* interface: Client Devices → spark-7787 →
  Settings → Fixed IP Address → `192.168.0.240` (it also has WiFi; forward to wired only).
- **Port forward:** Settings → Port Forwarding (under Routing or Security depending on
  version) → `headscale-https`: TCP, WAN port 443 → `192.168.0.240:443`, From: Any.
- UDP 3478 forward only needed if the embedded DERP relay is ever enabled (it is not;
  clients use Tailscale's public DERP servers).
- Hairpin NAT is automatic, so `headscale.bwt.sh` works from inside the LAN too.

### 3. Headscale server (on the Spark)

```sh
# install (arm64 .deb from github.com/juanfont/headscale releases)
curl -sL -o /tmp/headscale.deb \
  https://github.com/juanfont/headscale/releases/download/v0.29.3/headscale_0.29.3_linux_arm64.deb
sudo apt-get install -y /tmp/headscale.deb
```

Edits to `/etc/headscale/config.yaml` (everything else left at package defaults —
SQLite at `/var/lib/headscale/db.sqlite`):

```yaml
server_url: https://headscale.bwt.sh
listen_addr: 192.168.0.240:443   # LAN IP, NOT 0.0.0.0 — see note below
tls_letsencrypt_hostname: "headscale.bwt.sh"
tls_letsencrypt_challenge_type: TLS-ALPN-01   # cert over 443; no port 80 needed
dns:
  base_domain: ts.bwt.sh
```

**2026-09-06 change:** `listen_addr` was originally `0.0.0.0:443` (every interface).
Narrowed to the LAN IP `192.168.0.240:443` — the same IP the WAN port-forward already
targets, so no change in reachability for `headscale.bwt.sh` — specifically to free up
port 443 on every *other* interface, including the tailnet IP `100.64.0.1`, which the
nginx reverse proxy (see "Reverse proxy" section below) needed for its own TLS listener.
Without this, nginx binding `100.64.0.1:443` would EADDRINUSE against headscale's
wildcard bind. Changing this requires `sudo systemctl restart headscale` — verify
`curl https://headscale.bwt.sh/health` still returns `{"status":"pass"}` afterward.

```sh
sudo systemctl enable headscale
sudo systemctl restart headscale   # NOTE: the .deb auto-starts on install with default
                                   # config — a plain `enable --now` won't reload it
sudo headscale users create btrachey
```

Let's Encrypt issuance happens automatically on the first inbound TLS connection once
the port forward is live (cert + renewals handled by headscale; current cert expires
2026-11-19 and renews itself). Verify: `curl https://headscale.bwt.sh/health` → `{"status":"pass"}`.

The packaged systemd unit already grants `CAP_NET_BIND_SERVICE`, so binding 443 as the
`headscale` user works out of the box.

### 4. Enrolling clients

Preauth-key flow (used for Linux/macOS):

```sh
# on the Spark
sudo headscale preauthkeys create --user 1 --expiration 15m
# on the client
tailscale up --login-server https://headscale.bwt.sh --authkey <key>
```

Interactive flow (used for iPhone): client shows a URL under
`https://headscale.bwt.sh/register`, which displays:

```sh
sudo headscale auth register --auth-id hskey-authreq-<...> --user btrachey
```

Per-platform notes:
- **Linux:** `curl -fsSL https://tailscale.com/install.sh | sh`
- **macOS:** `brew install tailscale && sudo brew services start tailscale` (system
  daemon, survives reboot). App Store client doesn't support custom control servers.
- **iOS:** Tailscale app + instructions at `https://headscale.bwt.sh/apple`
- iOS devices may register as `localhost`; fix with
  `sudo headscale nodes rename <name> --identifier <id>`

### 5. Extra MagicDNS records (app names)

Headscale can serve extra A records beyond the node names (since v0.24).
In use:
- **`chat.ts.bwt.sh`** → `100.64.0.1` (LibreChat on the Spark, fronted by the
  nginx+certbot reverse proxy — see "Reverse proxy" section below for real HTTPS).

- One-time config: `extra_records_path: /etc/headscale/extra-records.json` under
  `dns:` in `/etc/headscale/config.yaml` (added 2026-08-21; required a restart).
- The JSON file is **hot-watched** — new records need no sudo and no restart, just
  edit `/etc/headscale/extra-records.json` (owned by `btrachey`):

```json
[
  { "name": "chat.ts.bwt.sh", "type": "A", "value": "100.64.0.1" }
]
```

- Only A/AAAA records are supported. These resolve **inside the tailnet only** —
  intentionally not mirrored to Route53 (the public `bwt.sh` zone does not serve
  `*.ts.bwt.sh`).

## Hermes dashboard on brians-mbp — decommissioned

Was reachable at `hermes.ts.bwt.sh` (2026-08-26 through 2026-09-06): a FastAPI
dashboard for the Nous Research hermes agent, fronted by a root LaunchDaemon
port-80→9119 forwarder on brians-mbp. That setup no longer exists — the
`hermes.ts.bwt.sh` extra-record, the `com.bwt.hermes80` LaunchDaemon, and the
`com.bwt.hermes-dashboard` LaunchAgent have all been removed/retired. No
current dependency on this; noted here only so a future "why is there a stale
hermes reference" question has an answer.

## Reverse proxy: nginx + certbot (`chat.ts.bwt.sh`)

Added 2026-09-06, replacing plain-HTTP-only access to LibreChat
(`http://chat.ts.bwt.sh:3080`, still works directly) with real, publicly-trusted
HTTPS at the port-less `https://chat.ts.bwt.sh` — same technique as
[garrido.io's Tailscale+custom-domain writeup](https://garrido.io/notes/tailscale-nextdns-custom-domains/),
adapted for headscale: DNS resolution is headscale's own `extra-records.json`
(above) rather than a NextDNS rewrite, since headscale has no equivalent to the
hosted Tailscale admin console's DNS/Nameservers integration NextDNS relies on.

**Why nginx+certbot over Caddy/Traefik:** deliberate choice for "the most
standard, most-documented option" over Caddy or Traefik (both considered —
Traefik's built-in Route53 DNS-01 support avoids a custom build, Caddy needs
`xcaddy` for the same). Tradeoff accepted: certbot's renewal is decoupled from
nginx, needs an explicit reload-after-renew step (see cron, below).

**Location:** `~/reverse-proxy/` on the Spark. Two Docker Compose services,
**not** apt-installed — this box has no passwordless sudo, so anything needing
root (package installs) is a non-starter for unattended setup/maintenance;
Docker sidesteps that since `btrachey` is already in the `docker` group.

- `nginx` (`nginx:1.27-alpine`) — `network_mode: host` (**not** bridge +
  published ports — see gotcha below), config in `./conf.d/chat.conf` explicitly
  binds `listen 100.64.0.1:80` / `listen 100.64.0.1:443 ssl` (host networking
  means nginx sees every host interface, so the tailnet-only restriction has to
  be in nginx's own `listen` directives, not a Docker port-publish). Also has
  `allow 100.64.0.0/10; deny all;` per-server-block as defense in depth. Proxies
  to `http://127.0.0.1:3080` (LibreChat's published port).
- `certbot` (`certbot/dns-route53:v5.8.0` — official image, route53 plugin
  pre-bundled, arm64-compatible, no custom build needed). Not a persistent
  service — `profiles: ["tools"]` so `docker compose up -d` doesn't start it;
  invoked on demand via `docker compose run --rm certbot <args>`. Credentials
  at `./aws-creds/credentials` (`[default]` profile, 600 perms) — the
  certbot-dns-route53 plugin has no `--credentials`-file flag, it uses boto3's
  standard credential chain, so this has to be a real `[default]` profile the
  container's own isolated `/root/.aws` resolves with zero extra env vars.

**AWS IAM:** a dedicated, scoped IAM user (`certbot-route53-dns01-bwt-sh`,
Terraform-managed in `certbot-dns01-iam.tf` in this repo) — deliberately
**not** the root/`personal` profile used elsewhere in this repo for Terraform
deploys. Permissions: `route53:ListHostedZones` (`*`), `route53:GetChange`
(`arn:aws:route53:::change/*`), `route53:ChangeResourceRecordSets` (scoped to
just the `bwt.sh` zone, `Z0853384MYSHD5N1HMFE`). A compromised Spark can only
ever touch `bwt.sh` DNS, nothing else in the AWS account. Access key/secret
placed manually via `terraform output -raw certbot_dns01_secret_access_key`
(never committed, never logged in plaintext).

**Gotcha hit during setup — Docker's userland-proxy masks the real client IP.**
First attempt used bridge networking with `ports: ["100.64.0.1:443:443", ...]`.
nginx's `allow 100.64.0.0/10` then 403'd every real tailnet client, because
nginx saw the Docker bridge gateway IP (e.g. `172.20.0.1`) as `$remote_addr`,
not the actual client — Docker's userland-proxy rewrites the apparent source IP
for published ports. Fixing this at the Docker daemon level (`--userland-proxy=false`
+ daemon restart) was ruled out: restarting the Docker daemon risks the GB10
freeze hazards on the SGLang inference container documented in
`SPARK-INFERENCE-PLAN.md` (that container has been running for days; a daemon
restart is exactly the kind of container-lifecycle event those hazards warn
about). Fix used instead: `network_mode: host` on the nginx container — the
same pattern already used for the `thinker` inference container — which
sidesteps Docker's bridge NAT entirely and preserves the real client IP.

**Port 443 conflict with headscale itself:** see the `listen_addr` note in the
"Headscale server" section above — headscale had to be narrowed from
`0.0.0.0:443` to `192.168.0.240:443` before nginx could bind `100.64.0.1:443`.

**Renewal:** `btrachey`'s user crontab (no sudo needed) —

```
0 3,15 * * * cd /home/btrachey/reverse-proxy && docker compose run --rm certbot renew --quiet >> /home/btrachey/reverse-proxy/renew.log 2>&1 && docker exec chat-nginx nginx -s reload >> /home/btrachey/reverse-proxy/renew.log 2>&1
```

Twice daily per standard certbot advice (renew is a no-op outside the ~30-day
pre-expiry window); nginx reload is unconditional and cheap either way — no
deploy-hook plumbing needed since certbot and nginx are separate containers.
Cert obtained 2026-09-06, expires 2026-12-06. `docker compose run --rm certbot
renew --dry-run` confirmed the full chain (credentials, plugin, cert lineage)
works, same day.

**To add another `*.ts.bwt.sh` service behind this proxy:** add the extra-record
in headscale (above), `docker compose run --rm certbot certonly --dns-route53
-d <new>.ts.bwt.sh` (reuses the existing Let's Encrypt account — no new
`-m`/`--agree-tos` needed), then a new `server { }` block in a new
`./conf.d/<new>.conf` file, `docker compose restart nginx`.

## Operations

| Task | How |
|---|---|
| Health check | `curl https://headscale.bwt.sh/health` |
| Logs | `sudo journalctl -u headscale -f` (on the Spark) |
| List nodes | `sudo headscale nodes list` |
| Upgrade | download new arm64 .deb, `apt-get install`, `systemctl restart headscale` |
| Add MagicDNS app record | edit `/etc/headscale/extra-records.json` (list of `name`/`type`/`value`) — hot-reloaded, no sudo |
| Reverse proxy status (Spark) | `cd ~/reverse-proxy && docker compose ps` |
| Reverse proxy logs (Spark) | `docker logs chat-nginx`; renewal log at `~/reverse-proxy/renew.log` |
| Force a cert renewal check (Spark) | `cd ~/reverse-proxy && docker compose run --rm certbot renew --dry-run` (add `--force-renewal`, no `--dry-run`, to actually renew early) |
| **Backup** | `/var/lib/headscale/` — both `db.sqlite` **and** `noise_private.key`; losing these means re-enrolling every node |
| Failure mode | if headscale is down, existing tunnels keep working; only new logins/key-renewals fail |

## Access & credentials

- SSH to Spark: `ssh btrachey@spark-7787.local` (key auth from work Mac's `~/.ssh/id_ed25519`)
- SSH to MBP: `ssh brian.tracey@192.168.0.61` (same key)
- AWS: profile `personal` (root account keys — used for Terraform deploys only,
  do NOT place on any service host) for the DDNS lambda + Terraform-managed
  infra in this repo; the scoped `certbot-route53-dns01-bwt-sh` IAM user (also
  Terraform-managed, see `certbot-dns01-iam.tf`) is what actually lives on the
  Spark for certbot's DNS-01 challenges
- Terraform state: `s3://btrachey-terraformstate/unifi-route53-ddns-303willow`
