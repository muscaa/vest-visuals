#!/usr/bin/env bash
# Sets up a fresh Ubuntu or Debian VPS: updates, Docker, the shared network, then NetBird and Komodo
# (deploy/base). It deliberately leaves the firewall and sshd alone: filtering is netcup's, in the Server Control
# Panel (see deploy/README.md), which also covers the ports Docker publishes, and root logs in with a password.
# Run as root from a clone of the repository, after filling in deploy/base/.env:
#   sudo ./deploy/bootstrap.sh
# Safe to run again.
set -euo pipefail

cd "$(dirname "$0")"

if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root: sudo $0" >&2
    exit 1
fi
if [ ! -f base/.env ]; then
    echo "Fill in deploy/base/.env first: cp deploy/base/.env.example deploy/base/.env" >&2
    exit 1
fi

echo "==> Updates, and installing them on their own from now on"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get upgrade -y
apt-get install -y ca-certificates curl git unattended-upgrades
dpkg-reconfigure -f noninteractive unattended-upgrades

echo "==> Docker"
if ! command -v docker >/dev/null; then
    curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker

# No firewall and no sshd changes here on purpose: netcup's firewall (SCP -> the server -> Firewall) allows
# 22/tcp, 80/tcp, 443/tcp, 3478/udp and 51830/udp, and root keeps password login. Nothing on the VPS filters
# anything, so a rule missing in the SCP is a port genuinely open to the internet.

echo "==> The network every stack shares"
# fixed addresses for the admin tools below .128, the VPS itself at .128, the rest handed out above it
if ! docker network inspect vest >/dev/null 2>&1; then
    docker network create vest --subnet 172.30.0.0/24 --ip-range 172.30.0.128/25 --gateway 172.30.0.128
fi

echo "==> NetBird and Komodo"
docker compose -f base/compose.yml --env-file base/.env up -d

cat <<'EOF'

Done. Next, on a new VPS (deploy/README.md has the details):
  1. From your computer: ssh -L 9120:172.30.0.9:9120 -L 8181:172.30.0.7:81 root@<vps>
  2. Komodo, http://localhost:9120 (user "admin"): add the stacks from the repository: db, app, edge, ops
  3. Nginx Proxy Manager, http://localhost:8181: the certificate and the proxy hosts, NetBird's included
  4. NetBird's dashboard: create the account and a setup key, put the key and COMPOSE_PROFILES=router in
     deploy/base/.env, and run this again
  5. Once connected over NetBird: drop the 22/tcp rule in netcup's firewall and SSH to 172.30.0.128 instead, so
     root's password login isn't reachable from the internet
EOF
