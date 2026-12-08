#!/bin/bash
#############################################################################
# OLS Observe - show / change the tenant (X-Scope-OrgID) of Prometheus remoteWrite entries
#
# Shows every remoteWrite entry with its current tenant, e.g.
#   [0] fintech-cert    tenant=rancher-cert    keep=x509_.*
#   [1] fintech-health  tenant=rancher-health  keep=probe_.*
# then changes the tenant of the entries you pick (default new tenant: rancher-health).
# Only the X-Scope-OrgID header changes: url, name, auth, regex, cluster, public_ip stay as they are.
# Uses kubectl patch (no editor), saves a backup first, then checks Prometheus reloaded.
#
# Note: dashboards "Certificate Monitoring" and "Rancher Health (Blackbox)" (Grafana org
#       "Customer Dashboard") both read tenant rancher-health. x509_ sent to rancher-cert
#       (older cert-install.sh) is NOT shown -> move that entry: NEW_TENANT=rancher-health SELECT=<n>
#
# Run on : a master node or the Rancher VM, as root, with kubeconfig of the cluster
# Usage  : bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/observe-tenant.sh)
#
# Optional env (otherwise asked):
#   NEW_TENANT=rancher-health  SELECT="0 2" | all   ASSUME_YES=y
#   KUBECONFIG=/root/.kube/<cluster>.yaml  WORKDIR=/root/observe  OBSERVE_HOST=metrics-gateway.olsxops.com
#############################################################################

PATH=$PATH:/var/lib/rancher/rke2/bin:/usr/local/bin
WORKDIR=${WORKDIR:-/root/observe}
OBSERVE_HOST=${OBSERVE_HOST:-metrics-gateway.olsxops.com}

bold=$(tput bold 2>/dev/null)
normal=$(tput sgr0 2>/dev/null)
RED='\e[0;31m'
GREEN='\e[0;32m'
YELLOW='\e[0;33m'
NC='\e[0m'

step() { echo ""; echo -e "${GREEN}${bold}==> $*${normal}${NC}"; }
ok()   { echo -e "  ${GREEN}[OK]${NC}   $*"; }
warn() { echo -e "  ${YELLOW}[WARN]${NC} $*"; }
info() { echo -e "         $*"; }
fail() { echo -e "  ${RED}[ERROR]${NC} $*"; exit 1; }

# ask VAR "question" "default" : keep env value if set, otherwise prompt with default
ask() {
        local var=$1 question=$2 default=$3 answer
        if [[ -n "${!var}" ]]; then
                echo "  $question: ${!var} (from env)"
                return
        fi
        read -r -p "  $question [$default]: " answer
        printf -v "$var" '%s' "${answer:-$default}"
}

TMPD=""
cleanup() { [[ -n "$TMPD" ]] && rm -rf "$TMPD"; }
trap cleanup EXIT

echo ""
echo -e "${RED}########################################################################################${NC}"
echo -e "  ${bold}OLS Observe${normal} - show / change remoteWrite tenant (X-Scope-OrgID)"
echo -e "${RED}########################################################################################${NC}"

#############################################################
step "1. Pre-check"
#############################################################
[[ $EUID -eq 0 ]] || fail "Run as root (sudo su first)"

if [[ -z "$KUBECONFIG" ]]; then
        for f in /etc/rancher/rke2/rke2.yaml /etc/rancher/k3s/k3s.yaml /root/.kube/config /root/.kube/kubeconfig \
                 /root/kube_config_*.yml /home/*/kube_config_*.yml /home/*/.kube/config; do
                if [[ -r "$f" ]]; then export KUBECONFIG=$f; break; fi
        done
fi
[[ -n "$KUBECONFIG" ]] || fail "No kubeconfig found. Rancher UI > cluster > Download KubeConfig, then: KUBECONFIG=/root/.kube/<cluster>.yaml bash <(curl ...)"
info "KUBECONFIG = $KUBECONFIG"

if ! command -v kubectl >/dev/null 2>&1; then
        if command -v k3s >/dev/null 2>&1; then
                kubectl() { k3s kubectl "$@"; }
        else
                warn "kubectl not found -> downloading a temporary kubectl to /tmp (removed at exit)"
                TMPD=$(mktemp -d /tmp/observe-tenant.XXXXXX)
                ARCH=$(uname -m); [[ "$ARCH" == aarch64 ]] && ARCH=arm64 || ARCH=amd64
                KV=$(curl -sL -m 15 https://dl.k8s.io/release/stable.txt)
                curl -sL -m 120 -o "$TMPD/kubectl" "https://dl.k8s.io/release/$KV/bin/linux/$ARCH/kubectl" && chmod +x "$TMPD/kubectl" \
                        && "$TMPD/kubectl" version --client >/dev/null 2>&1 || fail "Cannot download kubectl"
                PATH=$TMPD:$PATH
        fi
fi

if ! KERR=$(kubectl get nodes 2>&1); then
        echo "$KERR" | grep -v memcache.go | head -3 | sed 's/^/         /'
        if grep -qiE 'system:unauthenticated|Unauthorized|token' <<<"$KERR"; then
                info "-> Kubeconfig token expired/deleted. Rancher UI > Cluster Management > cluster > Download KubeConfig,"
                info "   save as /root/.kube/<cluster>.yaml and run with KUBECONFIG=/root/.kube/<cluster>.yaml"
        fi
        fail "Cannot reach the cluster with $KUBECONFIG"
fi
ok "Cluster reachable: $(kubectl get nodes --no-headers | wc -l) nodes"

#############################################################
step "2. Prometheus"
#############################################################
mapfile -t PLIST < <(kubectl get prometheus -A --no-headers 2>/dev/null | awk '{print $1" "$2}')
[[ ${#PLIST[@]} -gt 0 ]] || fail "No Prometheus object in this cluster"
if [[ ${#PLIST[@]} -gt 1 ]]; then
        echo "  More than one Prometheus:"
        for i in "${!PLIST[@]}"; do echo "    $((i+1))) ${PLIST[$i]}"; done
        ask PSEL "Which one (number)" "1"
        PLINE=${PLIST[$((PSEL-1))]}
        [[ -n "$PLINE" ]] || fail "Invalid choice"
else
        PLINE=${PLIST[0]}
fi
PNS=${PLINE%% *}; PNAME=${PLINE##* }
ok "Using prometheus $PNAME in namespace $PNS"

pjp() { kubectl get prometheus -n "$PNS" "$PNAME" -o jsonpath="$1" 2>/dev/null; }

#############################################################
step "3. Current remoteWrite tenants"
#############################################################
NRW=$(pjp '{range .spec.remoteWrite[*]}{.url}{"\n"}{end}' | grep -c .)
[[ $NRW -gt 0 ]] || fail "No remoteWrite in prometheus $PNAME -> add one first (observe-remotewrite.sh / cert-install.sh)"

declare -a R_NAME R_URL R_TEN R_KEEP R_HASHDR
printf "  %-4s %-24s %-18s %-22s %-14s %s\n" "#" "name" "tenant" "keep" "cluster" "url"
printf "  %-4s %-24s %-18s %-22s %-14s %s\n" "--" "----" "------" "----" "-------" "---"
for ((i=0; i<NRW; i++)); do
        R_NAME[$i]=$(pjp "{.spec.remoteWrite[$i].name}")
        R_URL[$i]=$(pjp "{.spec.remoteWrite[$i].url}")
        R_TEN[$i]=$(pjp "{.spec.remoteWrite[$i].headers.X-Scope-OrgID}")
        R_KEEP[$i]=$(pjp "{.spec.remoteWrite[$i].writeRelabelConfigs[?(@.action==\"keep\")].regex}")
        R_HASHDR[$i]=$(pjp "{.spec.remoteWrite[$i].headers}")
        c=$(pjp "{.spec.remoteWrite[$i].writeRelabelConfigs[?(@.targetLabel==\"cluster\")].replacement}")
        printf "  %-4s %-24s %-18s %-22s %-14s %s\n" "[$i]" "${R_NAME[$i]:-<none>}" "${R_TEN[$i]:-<none>}" "${R_KEEP[$i]:-<all>}" "${c:--}" "${R_URL[$i]}"
done

#############################################################
step "4. Choose"
#############################################################
ask NEW_TENANT "New tenant (X-Scope-OrgID)" "rancher-health"
[[ "$NEW_TENANT" =~ ^[A-Za-z0-9._-]+$ ]] || fail "Tenant: letters, numbers, . _ - only"

# default selection: OLS entries not yet on the new tenant
DEF_SEL=""
for ((i=0; i<NRW; i++)); do
        [[ "${R_URL[$i]}" == *"$OBSERVE_HOST"* && "${R_TEN[$i]}" != "$NEW_TENANT" ]] && DEF_SEL+="$i "
done
DEF_SEL=${DEF_SEL% }
if [[ -z "$DEF_SEL" && -z "$SELECT" ]]; then
        ok "All $OBSERVE_HOST entries already use tenant $NEW_TENANT - nothing to change"
        exit 0
fi
ask SELECT "Entries to change (numbers, e.g. 0 or 0 2, or all)" "$DEF_SEL"
[[ "$SELECT" == all ]] && SELECT=$(seq -s ' ' 0 $((NRW-1)))

SEL=()
for s in ${SELECT//,/ }; do
        [[ "$s" =~ ^[0-9]+$ && $s -lt $NRW ]] || fail "Invalid entry number: $s (0..$((NRW-1)))"
        [[ " ${SEL[*]} " == *" $s "* ]] || SEL+=("$s")
done
[[ ${#SEL[@]} -gt 0 ]] || fail "Nothing selected"

#############################################################
step "5. Plan"
#############################################################
PATCH=""
CHANGED=()
UNDO=""
for i in "${SEL[@]}"; do
        old=${R_TEN[$i]}
        if [[ "$old" == "$NEW_TENANT" ]]; then
                info "[$i] ${R_NAME[$i]}: already $NEW_TENANT - skip"
                continue
        fi
        echo -e "  [$i] ${bold}${R_NAME[$i]:-<none>}${normal}   tenant: ${RED}${old:-<none>}${NC} -> ${GREEN}$NEW_TENANT${NC}   (keep=${R_KEEP[$i]:-<all>})"
        if [[ -n "$old" ]]; then
                PATCH+="{\"op\":\"test\",\"path\":\"/spec/remoteWrite/$i/headers/X-Scope-OrgID\",\"value\":\"$old\"},"
                PATCH+="{\"op\":\"replace\",\"path\":\"/spec/remoteWrite/$i/headers/X-Scope-OrgID\",\"value\":\"$NEW_TENANT\"},"
                UNDO+="{\"op\":\"replace\",\"path\":\"/spec/remoteWrite/$i/headers/X-Scope-OrgID\",\"value\":\"$old\"},"
        elif [[ -n "${R_HASHDR[$i]}" ]]; then
                PATCH+="{\"op\":\"add\",\"path\":\"/spec/remoteWrite/$i/headers/X-Scope-OrgID\",\"value\":\"$NEW_TENANT\"},"
                UNDO+="{\"op\":\"remove\",\"path\":\"/spec/remoteWrite/$i/headers/X-Scope-OrgID\"},"
        else
                PATCH+="{\"op\":\"add\",\"path\":\"/spec/remoteWrite/$i/headers\",\"value\":{\"X-Scope-OrgID\":\"$NEW_TENANT\"}},"
                UNDO+="{\"op\":\"remove\",\"path\":\"/spec/remoteWrite/$i/headers\"},"
        fi
        CHANGED+=("$i")
        [[ "${R_URL[$i]}" != *"$OBSERVE_HOST"* ]] && warn "[$i] url is not $OBSERVE_HOST (${R_URL[$i]}) - are you sure?"
        if [[ "${R_KEEP[$i]}" == *x509* && "$NEW_TENANT" != rancher-health ]]; then
                warn "[$i] sends x509_ -> after this, certs are NOT in 'Certificate Monitoring' (that dashboard reads rancher-health)"
        fi
        if [[ "${R_KEEP[$i]}" == *probe* && "$NEW_TENANT" != rancher-health ]]; then
                warn "[$i] sends probe_ -> after this, probes are NOT in 'Rancher Health (Blackbox)' (that dashboard reads rancher-health)"
        fi
done
[[ ${#CHANGED[@]} -gt 0 ]] || { ok "Nothing to change"; exit 0; }
PATCH="[${PATCH%,}]"
UNDO="[${UNDO%,}]"

if [[ "$ASSUME_YES" != y ]]; then
        echo ""
        read -r -p "  Apply now? [y/N]: " GO
        [[ "$GO" =~ ^[Yy]$ ]] || { echo "  Cancelled - nothing changed."; exit 0; }
fi

#############################################################
step "6. Apply"
#############################################################
mkdir -p "$WORKDIR"
BACKUP="$WORKDIR/prometheus-$PNAME.$(date +%Y%m%d-%H%M%S).backup.yaml"
kubectl get prometheus -n "$PNS" "$PNAME" -o yaml > "$BACKUP" || fail "Cannot back up the Prometheus object"
ok "Backup: $BACKUP"

T_PATCH=$(date +%s)
kubectl patch prometheus -n "$PNS" "$PNAME" --type=json -p="$PATCH" \
        || fail "kubectl patch failed - the object changed since it was read? Run the script again (backup: $BACKUP)"
for i in "${CHANGED[@]}"; do
        ok "[$i] ${R_NAME[$i]} -> tenant $(pjp "{.spec.remoteWrite[$i].headers.X-Scope-OrgID}")"
done

case "$PNAME" in rancher-monitoring-*|kube-prometheus-stack-*)
        warn "Prometheus is Helm-managed: also change it in the app values"
        info "(Rancher > Apps > Installed Apps > ${PNAME%-prometheus} > Edit YAML > prometheus.prometheusSpec.remoteWrite)"
        info "or the next upgrade of the monitoring app puts the old value back" ;;
esac

#############################################################
step "7. Verify (Prometheus reloads config in 1-3 min, waiting up to 4 min)"
#############################################################
PPOD=$(kubectl get pod -n "$PNS" -l "operator.prometheus.io/name=$PNAME" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
[[ -z "$PPOD" ]] && PPOD="prometheus-$PNAME-0"
pval() { kubectl exec -n "$PNS" "$PPOD" -c prometheus -- promtool query instant http://localhost:9090 "$1" 2>/dev/null \
        | grep ' => ' | awk -F' => ' 'NR==1{split($2,a," "); print a[1]}'; }

if [[ "$(pval 'vector(1)')" != 1 ]]; then
        warn "Cannot query Prometheus (kubectl exec not allowed?) - check later with observe-check.sh"
else
        LOADED=""
        for i in $(seq 1 24); do
                TS=$(pval 'max(prometheus_config_last_reload_success_timestamp_seconds)')
                if [[ -n "$TS" ]] && awk "BEGIN{exit !($TS >= $T_PATCH)}"; then LOADED=1; break; fi
                printf "\r         waiting for Prometheus to reload the config... %ss " "$((i*10))"
                sleep 10
        done
        echo ""
        if [[ -n "$LOADED" ]]; then
                ok "Prometheus reloaded the new config"
                sleep 20
                for i in "${CHANGED[@]}"; do
                        n=${R_NAME[$i]}
                        [[ -z "$n" ]] && continue
                        S=$(pval "sum(rate(prometheus_remote_storage_samples_total{remote_name=\"$n\"}[1m]))")
                        F=$(pval "sum(rate(prometheus_remote_storage_samples_failed_total{remote_name=\"$n\"}[1m]))")
                        if [[ -n "$F" ]] && awk "BEGIN{exit !($F > 0)}"; then
                                warn "[$i] $n: samples FAILING after the change - check: kubectl logs -n $PNS $PPOD -c prometheus | grep -i remote | tail"
                        elif [[ -n "$S" ]] && awk "BEGIN{exit !($S > 0)}"; then
                                ok "[$i] $n: sending (${S%.*}/s), no failures"
                        else
                                info "[$i] $n: nothing sent in the last minute (no matching metrics yet?)"
                        fi
                done
        else
                warn "Prometheus did not reload within 4 min - check: kubectl get prometheus -n $PNS $PNAME -o jsonpath='{.status.conditions}'"
                info "or restart it: kubectl delete pod -n $PNS $PPOD"
        fi
fi

echo ""
echo -e "${GREEN}${bold}Done.${normal}${NC} tenant -> $NEW_TENANT for: $(for i in "${CHANGED[@]}"; do printf '%s ' "${R_NAME[$i]:-[$i]}"; done)"
echo "  Grafana    : wait 2-3 min, then reload the dashboard page (F5)"
echo "  Full check : bash <(curl -s https://raw.githubusercontent.com/Hayato360/Script/refs/heads/main/observe-check.sh)"
echo "  Undo       : kubectl patch prometheus -n $PNS $PNAME --type=json -p='$UNDO'"
echo "  Backup     : $BACKUP"
echo ""
