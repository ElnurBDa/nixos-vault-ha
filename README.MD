This repo provisions a 3-node HashiCorp Vault HA cluster on NixOS using integrated Raft storage and TLS. It's a reproducible homelab/lab-grade setup — declarative Nix configs for each node, plus a step-by-step runbook covering VM creation, partitioning, TLS PKI generation, init/unseal, and verification. Production hardening notes (auto-unseal, audit logging, snapshots, secrets management) are listed but not implemented.

# Vault HA Cluster on NixOS (VMware) — Setup Guide

Three-node HashiCorp Vault cluster, Raft integrated storage, TLS, on NixOS 25.11
VMware VMs. Domain: `elnurbda.com`.

| Host | Hostname | IP | Raft node_id | Config file |
|------|----------|----|--------------| ----------- |
| 1 | vault-1 | 192.168.110.11 | vault-1 | `configuration.nix` |
| 2 | vault-2 | 192.168.110.12 | vault-2 | `configuration-vault-2.nix` |
| 3 | vault-3 | 192.168.110.13 | vault-3 | `configuration-vault-3.nix` |

Gateway `192.168.110.2`, /24. Each VM: 2 vCPU / 4 GB / 30 GB SSD, BIOS firmware.

`vault-ha.nix` is **identical on all three hosts** — only the per-host
`configuration*.nix` differs (hostname, IP, nodeId, fqdn, peers, bindAddress).

> **Build order matters:** install all three nodes and get each to
> `active (running)` / sealed FIRST, then run `vault operator init` on vault-1
> ONCE (section 8). vault-1 becomes the Raft bootstrap leader; 2 and 3 auto-join.

---

## 0. VMware VM settings (per VM)

- Firmware: **BIOS** (VM Options → Boot Options, not UEFI).
- Disk: 30 GB SCSI, NIC: **NAT** (or Bridged), type E1000 or VMXNET3.
- Mount `nixos-minimal-25.11-x86_64` ISO, boot order CD first.

---

## 1. Boot the ISO and partition (BIOS / MBR)

```bash
[ -d /sys/firmware/efi ] && echo UEFI || echo BIOS   # expect: BIOS
lsblk                                                # expect disk: sda (30G)

sudo parted /dev/sda -- mklabel msdos
sudo parted /dev/sda -- mkpart primary 1MiB 100%
sudo parted /dev/sda -- set 1 boot on
sudo mkfs.ext4 -L nixos /dev/sda1
lsblk -f                                             # sda1 -> ext4, label nixos
```

> Run each line separately. Pasting several at once lets parted's
> "Information: ..." message bleed onto the next command and corrupt the device
> argument (`mkfs.ext4: invalid blocks 'You'`).

---

## 2. Mount and generate base config

```bash
sudo mount /dev/disk/by-label/nixos /mnt
sudo nixos-generate-config --root /mnt
```

**Never edit `hardware-configuration.nix`** — auto-generated.

---

## 3. Install the config files

```bash
# Replace configuration.nix with the right per-host file:
sudo nano /mnt/etc/nixos/configuration.nix
#   Clear (hold Ctrl+K), paste configuration.nix (host1) /
#   configuration-vault-2.nix (host2) / configuration-vault-3.nix (host3).

# Create the shared Vault module (same on all hosts):
sudo nano /mnt/etc/nixos/vault-ha.nix
```

**Edit before installing:** set `users.users.admin.openssh.authorizedKeys.keys`
to your real public key (`cat ~/.ssh/id_ed25519.pub`). Until then, console login
works via `admin` / `changeme` (`initialPassword`).

Already baked in: `allowUnfreePredicate` (permits Vault's BSL license),
`initialPassword` (no lockout), `openssl` in `systemPackages` (for cert gen).

---

## 4. Install

```bash
sudo nixos-install --dry-run 2>&1 | tail -20    # optional syntax check
sudo nixos-install                              # SET A ROOT PASSWORD when prompted
sudo reboot                                     # eject ISO / set boot order to disk
```

---

## 5. First-boot verification

```bash
ssh admin@<host-ip>          # or VMware console as admin / changeme, then: passwd
ip a show ens33              # correct static IP
ip r                         # default via 192.168.110.2
systemctl status vault       # WILL be failing pre-TLS — expected
journalctl -u vault -n 20 --no-pager
```

Expected pre-TLS error:
`error loading TLS cert: open /var/lib/vault-secrets/cert.pem: no such file`.
Normal — fix it in section 6.

---

## 6. Generate TLS certs (private CA) — do ONCE for all three

`openssl` is in `systemPackages`, so run this on any installed node (or your
workstation). On the live ISO instead, prefix with `nix-shell -p openssl`.

```bash
mkdir -p ~/vault-pki && cd ~/vault-pki

# 1) Private CA
openssl genrsa -out ca.key 4096
openssl req -x509 -new -nodes -key ca.key -sha256 -days 3650 \
  -subj "/CN=elnurbda.com Vault CA" -out ca.pem

# 2) Per-node key + cert with correct SANs
for n in 1 2 3; do
  ip="192.168.110.1${n}"
  fqdn="vault-${n}.elnurbda.com"
  openssl genrsa -out vault-${n}.key 2048
  cat > vault-${n}.cnf <<EOF
[req]
distinguished_name = dn
req_extensions = ext
prompt = no
[dn]
CN = ${fqdn}
[ext]
subjectAltName = DNS:${fqdn},DNS:vault-${n},IP:${ip},IP:127.0.0.1
EOF
  openssl req -new -key vault-${n}.key -out vault-${n}.csr -config vault-${n}.cnf
  openssl x509 -req -in vault-${n}.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
    -out vault-${n}.pem -days 825 -sha256 -extfile vault-${n}.cnf -extensions ext
done
```

Push peer cert sets from the node that holds `~/vault-pki`:

```bash
scp ~/vault-pki/{ca.pem,vault-2.pem,vault-2.key} admin@192.168.110.12:/tmp/
scp ~/vault-pki/{ca.pem,vault-3.pem,vault-3.key} admin@192.168.110.13:/tmp/
```

On EACH node, place its OWN cert set (swap the number N per host):

```bash
sudo cp /tmp/vault-N.pem /var/lib/vault-secrets/cert.pem
sudo cp /tmp/vault-N.key /var/lib/vault-secrets/key.pem
sudo cp /tmp/ca.pem      /var/lib/vault-secrets/ca.pem
sudo chown -R vault:vault /var/lib/vault-secrets
sudo chmod 640 /var/lib/vault-secrets/cert.pem /var/lib/vault-secrets/ca.pem
sudo chmod 600 /var/lib/vault-secrets/key.pem

# world-readable CA copy so the CLI works without sudo (CA cert is non-secret):
sudo cp /var/lib/vault-secrets/ca.pem /etc/ssl/certs/vault-ca.pem
sudo chmod 644 /etc/ssl/certs/vault-ca.pem

sudo systemctl reset-failed vault    # clear crash-loop rate-limit
sudo systemctl restart vault
systemctl status vault               # -> active (running), sealed
```

> `reset-failed` is required if you saw `Start request repeated too quickly` —
> systemd's restart limiter won't retry until reset.

---

## 7. Per-host field reference

Only these differ between the `configuration*.nix` files (already set in the
provided files — listed for future edits):

| Field | vault-1 | vault-2 | vault-3 |
|-------|---------|---------|---------|
| `networking.hostName` | vault-1 | vault-2 | vault-3 |
| interface IP | .11 | .12 | .13 |
| `vault-ha.nodeId` | vault-1 | vault-2 | vault-3 |
| `vault-ha.fqdn` | vault-1.elnurbda.com | vault-2... | vault-3... |
| `vault-ha.peers` | 2,3 | 1,3 | 1,2 |
| `vault-ha.bindAddress` | .11 | .12 | .13 |

Everything else (hosts block, gateway, SSH, disk tweaks, module) is identical.

---

## 8. Initialize and unseal — ONCE, on vault-1, after all three are sealed

```bash
export VAULT_ADDR=https://vault-1.elnurbda.com:8200
export VAULT_CACERT=/etc/ssl/certs/vault-ca.pem      # readable copy from section 6

vault operator init -key-shares=5 -key-threshold=3
```

**SAVE the 5 unseal keys + initial root token** — shown once, unrecoverable.

Unseal vault-1 (3 of 5 keys):

```bash
vault operator unseal   # key 1
vault operator unseal   # key 2
vault operator unseal   # key 3
```

Unseal vault-2 and vault-3 with the SAME keys:

```bash
# on each peer:
export VAULT_ADDR=https://vault-2.elnurbda.com:8200   # .13 for vault-3
export VAULT_CACERT=/etc/ssl/certs/vault-ca.pem
vault operator unseal   # x3
```

---

## 9. Verify HA

```bash
export VAULT_ADDR=https://vault-1.elnurbda.com:8200
export VAULT_CACERT=/etc/ssl/certs/vault-ca.pem
export VAULT_TOKEN=<initial-root-token>

vault status                  # Sealed=false, HA Mode=active/standby
vault operator raft list-peers
#   expect 3 entries: 1 leader + 2 followers, all "voter"
```

Smoke test — prove the cluster actually stores and serves secrets, and that a
standby proxies to the leader:

```bash
# enable a KV v2 store and write a secret (on vault-1):
vault secrets enable -path=secret kv-v2
vault kv put secret/test hello=world
vault kv get secret/test

# read the SAME secret through a standby (proves cluster coherence):
VAULT_ADDR=https://vault-2.elnurbda.com:8200 \
VAULT_CACERT=/etc/ssl/certs/vault-ca.pem \
VAULT_TOKEN=<root-token> vault kv get secret/test     # -> hello=world
```

> Optional: add the two `export` lines to `~/.bashrc` on each node so you don't
> re-export every session.

---

## 9b. Access the Web UI

URL: `https://vault-1.elnurbda.com:8200/ui` (any node works; a standby redirects
to the leader). Login method **Token**, paste the initial root token.

From a machine OUTSIDE the cluster (e.g. your workstation), two prerequisites:

1. **Name resolution** — the `/etc/hosts` entries only exist on the nodes. Either
   add the mapping locally, or just use the IP (cert SANs include the IPs):

   ```bash
   echo "192.168.110.11 vault-1.elnurbda.com" | sudo tee -a /etc/hosts
   # …or browse straight to https://192.168.110.11:8200/ui
   ```

2. **CA trust** — the browser won't trust the private CA. For a lab, click
   through the warning. To do it cleanly, import the CA:

   ```bash
   scp admin@192.168.110.11:/etc/ssl/certs/vault-ca.pem ~/vault-ca.pem
   sudo cp ~/vault-ca.pem /usr/local/share/ca-certificates/vault-ca.crt
   sudo update-ca-certificates           # Chrome (system store) on Linux
   # Firefox: Settings > Privacy & Security > Certificates > Authorities > Import
   ```

Reachability check before debugging the browser:

```bash
curl --cacert ~/vault-ca.pem https://192.168.110.11:8200/v1/sys/health
# JSON back = network + TLS fine, only browser trust remains.
# hang / refused = firewall/routing between workstation and VM.
```

> Don't operate day-to-day as root via the UI. Set up a real auth method
> (userpass / OIDC) and reserve the root token for emergencies.

---

## 10. Production follow-ups (not yet done)

- **Auto-unseal**: uncomment a `seal` stanza in `vault-ha.nix` (KMS or transit)
  so you don't manually unseal three nodes after every reboot.
- **Audit device**: `vault audit enable file file_path=/var/log/vault/audit.log`
  (logrotate already wired for this path).
- **Raft snapshots**: `vault operator raft snapshot save` on a timer, off-host.
- **Secrets mgmt**: move TLS material + seal tokens to `agenix` / `sops-nix`.
- **Load balancer**: TCP passthrough (not TLS-terminating) in front of the API.

