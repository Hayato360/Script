# install-rancher


bash <(curl -s **URL RAW**)

bash <(curl -s https://raw.githubusercontent.com/Jerlamai69/rancher/refs/heads/main/haproxy.sh?token=GHSAT0AAAAAADHONWJQ66GDN2J22XWIBRWC2DXOYEQ)

## Rancher v2.15+ Monitoring (kube-prometheus-stack + Monitoring Dashboards)

Run on the Rancher VM as root, with the downstream cluster kubeconfig:

```bash
bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/rancher-monitoring-v2.sh)
```

## OLS Observe check (read-only: Prometheus / Cert / Blackbox)

Run on a master node or the Rancher VM (needs kubectl + kubeconfig). Changes nothing:

```bash
bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/observe-check.sh)
```

## Blackbox add-on (for clusters that already have Cert / remoteWrite)

Installs blackbox-exporter + CoreDNS and Rancher /healthz probes (no TCP probe).
Asks you for: cluster name, Rancher URL, DNS target. Everything else is auto-detected.

```bash
bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/blackbox-install.sh)
```

## Add cluster to OLS Observe (remoteWrite, manual step "edit by kubectl")

Appends the manual's remoteWrite block (tenant rancher-health, regex x509_.*|probe_.*).
Asks only: name, cluster, public_ip. Creates secret mimir-auth if missing (asks user/password).

```bash
bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/observe-remotewrite.sh)
```

## Cert monitoring (x509-certificate-exporter + remoteWrite tenant rancher-health)

Installs enix/x509-certificate-exporter on control-plane nodes + ServiceMonitor, and adds
remoteWrite "<cluster>-cert" (tenant rancher-health, keep x509_.*) for the Certificate Monitoring dashboard.

The Certificate Monitoring dashboard reads tenant **rancher-health** (same data source as the Blackbox
dashboard). Clusters installed with an older version of this script send x509_ to tenant rancher-cert
and do not show up: `observe-check.sh` reports Cert FAIL with the fix command, which is
`NEW_TENANT=rancher-health SELECT=<n> observe-tenant.sh` (see below).

```bash
bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/cert-install.sh)
```

## Change remoteWrite tenant (X-Scope-OrgID)

Lists every remoteWrite entry with its current tenant, then changes the tenant of the entries you pick
(default rancher-health). Only the X-Scope-OrgID header changes. Backup + undo command printed.

```bash
bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/observe-tenant.sh)
```
