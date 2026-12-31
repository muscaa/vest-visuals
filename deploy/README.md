# Deploying

One VPS runs everything with Docker, and almost nothing on it is irreplaceable: the compose files are in this folder,
the images in GitHub's registry, the files in R2, the secrets in the password manager, and the database is backed up
to R2 every night. Rebuilding is: run `bootstrap.sh`, add the stacks in Komodo, restore the latest dump, set up the
proxy hosts, restore NetBird's data, point DNS at the new VPS.

```
                Cloudflare (DNS, proxy, Turnstile, R2)
                        │  https, ports 80/443
┌─────────────── VPS ───┼────────────────────────────────────────────────┐
│  edge   nginx proxy manager → app, netbird                             │
│  app    vest-visuals (ghcr.io image) ← migrate (runs first, then exits)│
│  db     postgres ← backup (nightly dump → R2)                          │
│  ops    whodb · uptime-kuma · dozzle          ┐ only over NetBird      │
│  base   komodo (bootstrap.sh)                 ┘                        │
│         netbird: server, dashboard, router    ← your devices, servers  │
└────────────────────────────────────────────────────────────────────────┘
```

| Folder | What | Deployed by |
| --- | --- | --- |
| `base/` | NetBird (the private network) and Komodo | `bootstrap.sh`, with `docker compose` |
| `stacks/db/` | Postgres 18, nightly backups to R2 | Komodo |
| `stacks/app/` | the app, its migrations before it | Komodo |
| `stacks/edge/` | Nginx Proxy Manager, the sites' HTTPS | Komodo |
| `stacks/ops/` | WhoDB, Uptime Kuma, Dozzle | Komodo |

The images the stacks pull aren't built here: the app's from the `Dockerfile` at the repository's root, the backup's
from `docker/backup/`, both by `.github/workflows/images.yml`.

Every stack is on the `vest` network (`172.30.0.0/24`), so they reach each other by service name (`postgres`,
`vest-visuals`). The admin tools have fixed addresses, reachable once connected to NetBird:

| What | Address |
| --- | --- |
| Komodo | http://172.30.0.9:9120 (user `admin`) |
| NetBird's dashboard | https://netbird.vestvisuals.ro |
| WhoDB | http://172.30.0.4:8080 (server `postgres`) |
| Uptime Kuma | http://172.30.0.5:3001 |
| Dozzle | http://172.30.0.6:8080 |
| Nginx Proxy Manager | http://172.30.0.7:81 |
| Postgres | 172.30.0.10:5432, for a local client |
| The VPS itself | `ssh root@172.30.0.128` |

Devices connect at https://vv1.vestvisuals.ro, which is public: they need it before they're on the network. It only
has what they use, signing in included; the dashboard and the API answer on the other name, and only over NetBird.
Also taken: 172.30.0.8 (NetBird's router) and 172.30.0.11 (its server).

## Before the first deploy

Once, outside the VPS:

1. **GitHub.** Push to `main` and check the `images` workflow built `vest-visuals` and `vest-visuals-backup` (Packages,
   on your profile).
2. **R2.** Buckets: `assets`, `avatars`, `portfolio`, `albums` (public, each on its own domain, e.g.
   `assets.vestvisuals.ro`; `avatars` must not allow listing), `uploads` (private, with the CORS rule the uploads
   need) and `vest-visuals-backups` (private). Two API tokens: one for the app's buckets, one for the backups' only.
3. **Cloudflare.**
   - SSL/TLS mode **Full (strict)**: Cloudflare to the VPS over HTTPS, with a real certificate (NPM gets one below).
   - An API token for the certificates: My Profile → API Tokens → "Edit zone DNS" template, zone `vestvisuals.ro`.
     NPM uses it to prove it owns the domain, through DNS, which works behind Cloudflare's proxy.
4. **Email.** In Resend, verify `vestvisuals.ro` and add the SPF, DKIM and DMARC records it shows.
5. **Secrets.** Fill in each `stack.env.example` and `base/.env.example` into a note per stack in the password
   manager, with the Cloudflare token. Generate `BETTER_AUTH_SECRET` with `openssl rand -base64 48`.

## Building the VPS (about an hour)

A netcup VPS running Ubuntu 24.04 or Debian 12, Generation 12 or newer so it has the SCP firewall, logged into as
root with the password from netcup's welcome email.

1. **Firewall.** In netcup's Server Control Panel, the server → Firewall → Configure, then allow inbound `22/tcp`,
   `80/tcp`, `443/tcp`, `3478/udp` (NetBird, STUN) and `51830/udp` (NetBird, direct connections), and nothing else.
   This is the only firewall: there's none on the VPS, which is the better arrangement anyway, because the SCP's rules
   sit in front of the host and so also cover the ports Docker publishes — a firewall on the VPS doesn't. While
   `22/tcp` is open to everything and root logs in with a password, narrow that one rule to your own address if you
   can; the last step closes it for good.
2. **DNS.** In Cloudflare, `A` records to the VPS's IP: the five sites (`vestvisuals.ro`, `a`, `media`, `software`,
   `admin`) proxied (orange cloud), and `vv1` **DNS only** (grey cloud), since Cloudflare doesn't pass STUN on.
   One more to `172.30.0.7`, also DNS only: `netbird`.
3. **Bootstrap.** The clone takes only `deploy/`, and only the file contents it needs: see "The VPS's clone" below.
   ```sh
   ssh root@<vps>
   git clone --filter=blob:none --no-checkout --single-branch --branch main \
       https://github.com/<owner>/vest-visuals /opt/vest-visuals
   cd /opt/vest-visuals
   git sparse-checkout set --no-cone '/deploy/'
   git checkout main
   cp deploy/base/.env.example deploy/base/.env && nano deploy/base/.env  # from the password manager
   ./deploy/bootstrap.sh
   ```
4. **A way in, for now.** From your computer, `ssh -L 9120:172.30.0.9:9120 -L 8181:172.30.0.7:81 root@<vps>`: Komodo is
   at http://localhost:9120, Nginx Proxy Manager at http://localhost:8181 once its stack runs.
5. **Stacks**, in Komodo, in this order: `db`, then restore the database if there's one to restore (below), `app`
   (`APP_VERSION` being the full sha of the commit to run, as tagged by the `images` workflow), `edge`, `ops`. Each is a
   new Stack on the server `vps`, from a git repo:

   | Field | Value |
   | --- | --- |
   | Name | `db`, `app`, `edge` or `ops`: it's also the compose project's name, which names the volumes |
   | Repo, branch | `<owner>/vest-visuals`, `main` |
   | Run directory | `deploy/stacks/<name>` |
   | File paths | `compose.yml` (Komodo looks for `compose.yaml` otherwise) |
   | Environment | the stack's block from the password manager; `edge` and `ops` have none |
   | Ignore services | `migrate`, on `app`: it's meant to exit |

   If the repository or its images are private, first add a GitHub token under Settings → Providers, for the git
   provider `github.com` and the registry `ghcr.io`, and pick those accounts in the stack.
6. **Nginx Proxy Manager**, http://localhost:8181. On the first visit it asks for an admin account (older versions
   start with `admin@example.com` / `changeme` instead: change it).
   - SSL Certificates → Add → Let's Encrypt: domains `vestvisuals.ro` and `*.vestvisuals.ro`, "Use a DNS Challenge",
     provider Cloudflare, with the token. One certificate for every site, renewed by NPM.
   - Hosts → Proxy Hosts → Add, one per site: `vestvisuals.ro`, `a.vestvisuals.ro`, `media.vestvisuals.ro`,
     `software.vestvisuals.ro`, `admin.vestvisuals.ro`. Each: scheme `http`, host `vest-visuals`, port `3000`;
     SSL tab: that certificate, "Force SSL" and "HTTP/2" on.
   - Two more for NetBird, with the same SSL tab (HTTP/2 is required here), "Cache Assets" off, and a file pasted into
     the Advanced tab:

     | Domain | Forwards to | Advanced |
     | --- | --- | --- |
     | `vv1.vestvisuals.ro` | `http`, `172.30.0.11`, `80` | `base/netbird-public.nginx.conf` |
     | `netbird.vestvisuals.ro` | `http`, `netbird-dashboard`, `80` | `base/netbird-dashboard.nginx.conf` |
7. **NetBird.** With a backup of its data, restore that instead (below).
   - The dashboard only answers over NetBird, which isn't there yet. In its proxy host's Advanced tab, change the
     address to `^172\.30\.0\.(128|8)$`, run `ssh -D 1080 root@<vps>`, and open https://netbird.vestvisuals.ro in a
     browser set to use the SOCKS5 proxy `localhost:1080`, DNS included (Firefox has a checkbox for it).
   - Create the account, then Settings → Authentication → Local MFA: signing in is still public.
   - Setup Keys → create a one-off key that assigns the group `routers`. Put it in `base/.env` as `NETBIRD_SETUP_KEY`,
     uncomment `COMPOSE_PROFILES=router`, and run `./deploy/bootstrap.sh` again: `vps-router` appears under Peers.
   - Networks → add `vps`: a resource `172.30.0.0/24` in a group `vps-network`, and the group `routers` as routing
     peer, masquerade left on.
   - On your computer, install the NetBird app, set its management URL to https://vv1.vestvisuals.ro and sign in.
     In the dashboard, put the device in a group `admins`.
   - Access Control → a policy from `admins` to `vps-network`, all protocols. Then delete the `Default` policy, which
     lets every device reach every other one. The addresses above now work.
   - Check the dashboard opens without the SOCKS proxy, then change its proxy host back to `^172\.30\.0\.8$`.
8. **Uptime Kuma**: monitors for `http://vest-visuals:3000/api/health` and each public host, a "Push" monitor for the
   backups (its url is the db stack's `BACKUP_HEARTBEAT_URL`), and Discord as notification.
9. **Check.** The sites open, signing in works, Uptime Kuma is green.
10. **Close SSH.** Connected to NetBird, check `ssh root@172.30.0.128` works, then delete the `22/tcp` rule in the
    SCP firewall. Root's password login is now reachable only through NetBird. Re-add the rule in the SCP, or use
    netcup's VNC console, if you ever need the way back in.

## Another server

For a project that runs elsewhere but is managed from here, or talks to something here. It needs Docker, but not this
folder, nor a public port for any of this.

1. **NetBird.** Create a setup key that assigns the group `servers`, then on the server, as root:
   ```sh
   curl -fsSL https://pkgs.netbird.io/install.sh | sh
   netbird up --management-url https://vv1.vestvisuals.ro --setup-key <key>
   ```
2. **Let it reach Komodo.** Once, in the network `vps`: a resource `172.30.0.9/32` in a group `komodo`, and a policy
   from `servers` to `komodo`, TCP `9120`. Nothing else here is reachable from it until a policy says so.
3. **Komodo's agent.** In Komodo, Settings → Onboarding, create a key, then on the server, as root:
   ```sh
   curl -sSL https://raw.githubusercontent.com/moghtech/komodo/main/scripts/setup-periphery.py | python3 - \
       --core-address="ws://172.30.0.9:9120" --connect-as="$(hostname)" --onboarding-key="<key>"
   systemctl enable periphery
   ```
   It shows up under Servers, and stacks can be deployed to it. Then remove `onboarding_key` from
   `/etc/komodo/periphery.config.toml`: it can add more servers.
4. **Between projects.** Devices reach each other at their NetBird addresses (`100.x`), directly and encrypted, as far
   as a policy allows: one per connection, only the port it needs. Publish the container's port on the server's NetBird
   address (`100.x.y.z:3000:3000`), not on all of them, or it's open to the internet too.

Its Docker networks can't use `172.30.0.0/24`: that range leads here.

The other way around, from the app to another server, needs NetBird on the VPS itself too (step 1, in a group of its
own): `netbird-router` only lets others in.

## Releasing

Push to `main`, wait for the `images` workflow, then in Komodo set `APP_VERSION` in the app stack's Environment to the
new commit's full sha, save, and Deploy. `migrate` applies the new migrations, then the app restarts. Rolling back is
setting the previous sha, as long as no migration in between removed something it needs.

Schema changes, in development:

```sh
# change src/lib/server/db/schema, then
npm run drizzle:generate   # writes drizzle/NNNN_*.sql; read it, commit it with the change
npm run drizzle:migrate    # applies it to your development database
```

`drizzle:push` stays for quick experiments only; anything going to production needs a generated migration.

## Backups

The `backup` container dumps the database every night at `BACKUP_SCHEDULE` (UTC) to
`s3://<S3_BUCKET>/postgres/<date>.dump(.enc)`, deletes dumps older than `BACKUP_KEEP_DAYS`, and pings
`BACKUP_HEARTBEAT_URL`. In Komodo, the container's Terminal (or `docker exec` over SSH):

```sh
# a backup now
sh -c '. /etc/backup.env && backup.sh'
# the backups there are
sh -c '. /etc/backup.env && restore.sh --list'
# restore the newest, or a given one; stop the app stack first, start it again after
sh -c '. /etc/backup.env && restore.sh'
sh -c '. /etc/backup.env && restore.sh 2026-11-05T02-00-00Z.dump.enc'
```

Restore one every few months, into a new VPS or a scratch database, to know it works. The dumps hold everything:
the app's tables, the accounts, the workflow engine's runs and the migrations' bookkeeping.

The rest isn't in there:

- **NetBird's data** (accounts, devices, policies) is only on the VPS, and without it every device has to join again.
  Take a copy after changing something in it, and keep it off the server; it also needs `NETBIRD_ENCRYPTION_KEY`:
  ```sh
  cd /opt/vest-visuals/deploy/base
  docker compose stop netbird-server
  docker compose cp -a netbird-server:/var/lib/netbird/. /root/netbird-backup
  docker compose start netbird-server
  ```
  To restore, on a VPS with the same `base/.env`: the same three commands, with the middle one being
  `docker compose cp -a /root/netbird-backup/. netbird-server:/var/lib/netbird/`.
- **Komodo's database** is dumped nightly to `/var/backups/komodo`, on the VPS. Losing it means adding the four stacks
  again, from the password manager.
- **Nginx Proxy Manager's settings**: the certificate and seven proxy hosts above, a few minutes to set up again.

## Good to know

- **One app container.** The nightly task, the live updates and the workflow worker expect a single instance; don't
  scale the app service.
- **Ports.** The firewall is netcup's, in the SCP: `22/tcp`, `80/tcp`, `443/tcp`, `3478/udp`, `51830/udp`. Nothing on
  the VPS filters anything, so a rule you forget there is a port genuinely open to the internet. Only NetBird and Nginx
  Proxy Manager publish ports at all; Komodo, Postgres, the backup container and the ops tools publish none, so
  they're reachable only from the `vest` network and over NetBird no matter what the firewall says — including
  Nginx Proxy Manager's own admin UI on 81.
- **SSH.** Root logs in with a password and `bootstrap.sh` doesn't touch sshd, so once NetBird works, delete the
  `22/tcp` rule in the SCP firewall: SSH then answers only at 172.30.0.128 (the host, from the private network), which
  takes password login off the internet entirely and is the main thing keeping it sane. Connect over NetBird and check
  `ssh root@172.30.0.128` works *before* deleting the rule.
- **If NetBird is down.** Devices sign in through Nginx Proxy Manager, so breaking the `edge` stack breaks new
  connections too. It's not a lockout: re-add the `22/tcp` rule in the SCP, or use netcup's VNC console, then the SSH
  tunnel from step 4 leads to Komodo and Nginx Proxy Manager, and step 7 has the way into NetBird's dashboard.
- **NetBird's SSH, RDP and VNC in the browser** don't work: they need `/ws-proxy/`, which isn't passed on. Komodo has
  terminals, and SSH works over NetBird.
- **The VPS's clone.** `/opt/vest-visuals` is a blobless, single-branch, sparse clone: the working tree holds
  `deploy/` and nothing else, and no other file's contents are ever downloaded (a couple of megabytes instead of
  eighty). `git pull` keeps it that way — sparse-checkout is saved in the clone, so every other path stays out of
  the working tree, newly added ones included. It's only what `bootstrap.sh` runs from; Komodo clones the
  repository itself for the stacks, into `/etc/komodo`.
- **A new VPS has a new IP.** Update the six `A` records in Cloudflare, and `VPS_IP` in `base/.env`.
- **Updates.** `bootstrap.sh` turns on Ubuntu's automatic security updates. Images: `postgres:18-alpine` gets patch
  releases on re-pull; bump the major version deliberately, with a dump and restore. NetBird's are pinned in
  `base/compose.yml`: raise them together, after taking a copy of its data, and run `bootstrap.sh` again.
