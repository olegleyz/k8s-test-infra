#!/bin/bash
# Experiment (M-SimX, #1450), not for main: on a GitHub-hosted runner that
# carries a real Mellanox VF, install Mokka with its simulated NICs on a
# one-node Kind cluster and record what the host, a host-sys pod and dranet
# see of the real device. Writes everything to $OUT and a summary to
# $GITHUB_STEP_SUMMARY. Exits 0 when the runner has no Mellanox function.

set -uo pipefail

: "${PROFILE:?}" "${RUNNER_TEMP:?}"
IMAGE_TAG=${IMAGE_TAG:-sha-c343d55}
OUT=${OUT:-$RUNNER_TEMP/out}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
NODE=mokka-control-plane
SUMMARY=$OUT/summary.md
mkdir -p "$OUT"/{host,node,probe,dranet,mokka}

# cap FILE 'shell command': record the command and its output, never fail.
cap() { local f=$1; shift; { echo "\$ $*"; bash -c "$*"; } >"$OUT/$f" 2>&1 || true; }
say() { echo "$*" | tee -a "$SUMMARY"; }
finish() { [[ -n ${GITHUB_STEP_SUMMARY:-} ]] && cat "$SUMMARY" >>"$GITHUB_STEP_SUMMARY"; exit "${1:-0}"; }

say "## Runner mlx5 check: $PROFILE"
say ""
cap host/identity.txt 'uname -a; nproc; free -g | head -2; lscpu | grep "Model name"; curl -s -m 3 -H Metadata:true "http://169.254.169.254/metadata/instance/compute/vmSize?api-version=2021-02-01&format=text"; echo'
say "- Runner: $(curl -s -m 3 -H Metadata:true 'http://169.254.169.254/metadata/instance/compute/vmSize?api-version=2021-02-01&format=text' || echo unknown), kernel $(uname -r)"

cap host/lspci-all.txt 'lspci -D -nn'
cap host/lspci-mellanox.txt 'lspci -D -nn -d 15b3:'
mapfile -t BDFS < <(lspci -D -d 15b3: | awk '{print $1}')
if (( ${#BDFS[@]} == 0 )); then
  say "- **No Mellanox function on this runner.** Nothing to check."
  echo "vf=none" >>"${GITHUB_OUTPUT:-/dev/null}"
  finish 0
fi
echo "vf=present" >>"${GITHUB_OUTPUT:-/dev/null}"
say "- Mellanox functions: \`$(lspci -D -nn -d 15b3: | tr '\n' ';')\`"

# --- Host baseline -----------------------------------------------------------
sudo apt-get update -qq >/dev/null 2>&1; sudo apt-get install -y -qq ibverbs-utils rdma-core >/dev/null 2>&1 || true
cap host/infiniband.txt 'ls -l /sys/class/infiniband/ /sys/class/infiniband_verbs/; for d in /sys/class/infiniband/*; do echo "$(basename $d) -> $(readlink $d)"; done'
cap host/dev-infiniband.txt 'ls -l /dev/infiniband'
cap host/net.txt 'ip -br link; for b in '"${BDFS[*]}"'; do for n in /sys/bus/pci/devices/$b/net/*; do [ -e "$n" ] && { echo "== $b $(basename $n)"; ethtool -i $(basename $n); }; done; done'
cap host/pci-detail.txt 'for b in '"${BDFS[*]}"'; do echo "== $b"; sudo lspci -vvv -s $b; echo "numa_node=$(cat /sys/bus/pci/devices/$b/numa_node)"; echo "driver=$(basename $(readlink /sys/bus/pci/devices/$b/driver))"; done'
cap host/pci-domains.txt 'ls /sys/bus/pci/devices | cut -d: -f1 | sort | uniq -c'
cap host/rdma.txt 'rdma link show; rdma dev show; ibv_devices; ibv_devinfo'
cap host/modules.txt 'lsmod | grep -E "^(mlx5|ib_|rdma)"'
declare -A HOST_RDMA=()
for d in /sys/class/infiniband/*; do [[ -e $d ]] && HOST_RDMA[$(basename "$d")]=$(readlink "$d"); done
say "- Host RDMA devices: $(for k in "${!HOST_RDMA[@]}"; do printf '`%s` -> `%s`; ' "$k" "${HOST_RDMA[$k]}"; done)"
say "- Host /dev/infiniband: \`$(ls /dev/infiniband 2>/dev/null | tr '\n' ' ')\`"

# --- Kind and Helm (versions and checksums as hack/e2e-ci-cluster.sh) -------
set -e
sudo curl -fsSL --retry 5 --retry-all-errors -o /usr/local/bin/kind https://kind.sigs.k8s.io/dl/v0.31.0/kind-linux-amd64
echo "eb244cbafcc157dff60cf68693c14c9a75c4e6e6fedaf9cd71c58117cb93e3fa  /usr/local/bin/kind" | sha256sum --check
sudo chmod 0755 /usr/local/bin/kind
curl -fsSL --retry 5 --retry-all-errors -o "$RUNNER_TEMP/helm.tgz" https://get.helm.sh/helm-v4.3.1-linux-amd64.tar.gz
echo "0403a88ae20913d11b10a2467b50087721fea7581736da6b9d3992f5357fe54b  $RUNNER_TEMP/helm.tgz" | sha256sum --check
sudo tar -xzf "$RUNNER_TEMP/helm.tgz" -C /usr/local/bin --strip-components=1 linux-amd64/helm
KIND_NODE_IMAGE=$(sed -n 's/^KIND_NODE_IMAGE *?= *//p' "$REPO/Makefile")
kind create cluster --image "$KIND_NODE_IMAGE" --config "$HERE/kind.yaml" --wait 180s
set +e
cap node/view.txt "docker exec $NODE sh -c 'ls -l /sys/class/infiniband/ /dev/infiniband; ls /sys/bus/pci/devices | cut -d: -f1 | sort | uniq -c'"

# --- Mokka with its simulated NICs (gate on, profile declares NIC slots) -----
# PROFILE=none is the control: the same checks without Mokka.
if [[ $PROFILE != none ]]; then
  if ! helm upgrade --install nvml-mock "$REPO/deployments/nvml-mock/helm/nvml-mock" -n mokka --create-namespace \
      --set gpu.profile="$PROFILE" --set image.tag="$IMAGE_TAG" -f "$HERE/nics-$PROFILE.yaml" --wait --timeout 10m \
      >"$OUT/mokka/helm.txt" 2>&1; then
    say "- **Mokka install failed**, see mokka/helm.txt"
    cap mokka/pods.txt 'kubectl -n mokka get pods -o wide; kubectl -n mokka describe pods'
    cap mokka/logs.txt 'kubectl -n mokka logs ds/nvml-mock --all-containers --tail=300'
    finish 1
  fi
  kubectl -n mokka rollout status ds/nvml-mock --timeout=300s >/dev/null 2>&1
  kubectl -n mokka port-forward ds/nvml-mock 19091:9091 >/dev/null 2>&1 &
  PF=$!; sleep 3
  cap mokka/readyz.txt 'curl -s localhost:19091/readyz?verbose; echo; curl -s localhost:19091/readyz; echo; curl -s localhost:19091/stagedz; echo'
  kill $PF 2>/dev/null
fi

# --- dranet v1.5.0 with the merged /sys, then the probe ----------------------
helm upgrade --install dranet oci://registry.k8s.io/networking/charts/dranet --version v1.5.0 \
  -n dranet --create-namespace -f "$HERE/dranet-values.yaml" --wait --timeout 5m >"$OUT/dranet/helm.txt" 2>&1
kubectl apply -f "$HERE/probe.yaml" >/dev/null
kubectl -n simx-probe rollout status ds/probe --timeout=300s >/dev/null 2>&1
sleep 20   # let dranet publish

cap mokka/events.txt 'kubectl get events -A -o wide --sort-by=.lastTimestamp'
cap mokka/pods.txt 'kubectl get pods -A -o wide'
cap mokka/logs.txt 'kubectl -n mokka logs ds/nvml-mock --all-containers --tail=500'

P=(kubectl -n simx-probe exec ds/probe --)
cap probe/lspci-mellanox.txt "${P[*]} lspci -D -nn -d 15b3:"
cap probe/lspci-all.txt "${P[*]} lspci -D -nn"
cap probe/infiniband.txt "${P[*]} sh -c 'ls -l /sys/class/infiniband/ /sys/class/infiniband_verbs/; for d in /sys/class/infiniband/*; do echo \"\$(basename \$d) -> \$(readlink \$d)\"; done'"
cap probe/dev-infiniband.txt "${P[*]} ls -l /dev/infiniband"
cap probe/rdma.txt "${P[*]} sh -c 'rdma link show; ibv_devices; ibv_devinfo -l'"
cap probe/pci-detail.txt "${P[*]} sh -c 'for b in ${BDFS[*]}; do echo \"== \$b\"; lspci -v -nn -s \$b; echo numa_node=\$(cat /sys/bus/pci/devices/\$b/numa_node); done'"
cap probe/net.txt "${P[*]} sh -c 'ip -br link; for b in ${BDFS[*]}; do ls /sys/bus/pci/devices/\$b/net 2>&1; done'"

cap dranet/view.txt "docker exec $NODE sh -c 'id=\$(crictl ps --name dranet -q | head -1); pid=\$(crictl inspect -o go-template --template \"{{.info.pid}}\" \$id); echo pid=\$pid; ls -l /proc/\$pid/root/dev/infiniband; ls -l /proc/\$pid/root/sys/class/infiniband/; for d in /proc/\$pid/root/sys/class/infiniband/*; do echo \"\$(basename \$d) -> \$(readlink \$d)\"; done; ls /proc/\$pid/root/sys/bus/pci/devices'"
cap dranet/logs.txt 'kubectl -n dranet logs ds/dranet --all-containers --tail=300'
kubectl get resourceslices -o json >"$OUT/dranet/resourceslices.json" 2>&1
jq -r '.items[] | select(.spec.driver=="dra.net") | .spec.devices[] | [.name, (.attributes["dra.net/pciAddress"].string // "-"), (.attributes["dra.net/rdma"].bool // "-"), (.attributes["dra.net/ifName"].string // "-"), (.attributes["resource.kubernetes.io/numaNode"].int // "-")] | @tsv' \
  "$OUT/dranet/resourceslices.json" >"$OUT/dranet/devices.tsv" 2>&1

# --- B7: claim the real VF through dranet ------------------------------------
mkdir -p "$OUT/claim"
sed "s/BDF/${BDFS[0]}/" "$HERE/claim.yaml" | kubectl apply -f - >"$OUT/claim/apply.txt" 2>&1
kubectl -n simx-probe wait --for=condition=ready pod/real-vf --timeout=240s >"$OUT/claim/wait.txt" 2>&1
C=(kubectl -n simx-probe exec real-vf --)
cap claim/status.txt 'kubectl -n simx-probe get pod real-vf -o wide; kubectl -n simx-probe get resourceclaim real-vf -o yaml; kubectl -n simx-probe describe pod real-vf | tail -25'
cap claim/dev-infiniband.txt "${C[*]} ls -l /dev/infiniband"
cap claim/infiniband.txt "${C[*]} sh -c 'ls -l /sys/class/infiniband/; for d in /sys/class/infiniband/*; do echo \"\$(basename \$d) -> \$(readlink \$d)\"; done'"
cap claim/ibv.txt "${C[*]} sh -c 'ibv_devices; ibv_devinfo'"
cap claim/dranet-logs.txt 'kubectl -n dranet logs ds/dranet --all-containers --tail=200'

# --- Verdicts ----------------------------------------------------------------
say ""
say "| # | Check | Result |"
say "|---|---|---|"
ev=$(grep -oE 'PCIDomainRemapped|PCIDomainClash|HostNICVisible|SysOverlayRDMANameClash' "$OUT/mokka/events.txt" | sort | uniq -c | tr '\n' ' ')
say "| B1 | Mokka events | ${ev:-none} |"
b2=""
for x in "${BDFS[@]}"; do
  h=$(lspci -D -nn -s "$x"); p=$(grep -F "$x" "$OUT/probe/lspci-mellanox.txt")
  [[ "$h" == "$p" ]] && b2+="\`$x\` same; " || b2+="\`$x\` differs (probe: \`${p:-missing}\`); "
done
say "| B2 | Real PCI function in the probe | $b2 |"
say "| B3 | Netdev | not checked: the VF's netdev stays in the runner's netns, outside Kind |"
b4=""
for k in "${!HOST_RDMA[@]}"; do
  bdf=$(grep -oE '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]' <<<"${HOST_RDMA[$k]}" | tail -1)
  pl=$(grep -E "^$k -> " "$OUT/probe/infiniband.txt" | sed 's/.* -> //')
  dl=$(grep -E "^$k -> " "$OUT/dranet/view.txt" | sed 's/.* -> //')
  pv=missing; [[ -n $pl ]] && { grep -qF "$bdf" <<<"$pl" && pv=real || pv="simulated (\`$pl\`)"; }
  dv=missing; [[ -n $dl ]] && { grep -qF "$bdf" <<<"$dl" && dv=real || dv="simulated (\`$dl\`)"; }
  b4+="\`$k\`: probe $pv, dranet $dv; "
done
say "| B4 | Host RDMA names in served views | $b4 |"
say "| B5 | dranet /dev/infiniband | \`$(sed -n '/dev\/infiniband/,/sys\/class/p' "$OUT/dranet/view.txt" | grep -E '^c[rwx-]{9}' | awk '{print $5$6, $NF}' | tr '\n' ' ')\` |"
b6=""
for x in "${BDFS[@]}"; do
  row=$(awk -F'\t' -v b="$x" '$2==b' "$OUT/dranet/devices.tsv")
  b6+="\`$x\`: ${row:-not published}; "
done
say "| B6 | dranet ResourceSlice (name, pci, rdma, ifName, numa) | ${b6//$'\t'/ / } |"
b7=$(grep -E '^c[rwx-]{9}' "$OUT/claim/dev-infiniband.txt" | awk '{print $5$6, $NF}' | tr '\n' ' ')
ibv=$(grep -E 'hca_id|state:|Failed|No IB|HCAs found|Couldn' "$OUT/claim/ibv.txt" | head -4 | tr '\n' ' ')
say "| B7 | Pod claiming the real VF | ready: $(grep -q 'condition met' "$OUT/claim/wait.txt" && echo yes || echo no); /dev/infiniband: \`${b7:-none}\`; ibv: ${ibv:-none} |"
say ""
say "dranet publishes $(wc -l <"$OUT/dranet/devices.tsv") devices; probe sees $(grep -c . "$OUT/probe/lspci-mellanox.txt") Mellanox lines (incl. the command)."
finish 0
