#!/usr/bin/env bash
# Deploy a subgraph to the graph-node running in EKS (namespace prod).
#
# The EKS graph-node pods each run a private IPFS (kubo) sidecar that only
# listens on loopback, so a deploy goes through a kubectl port-forward: files
# are uploaded to the pod's own IPFS and the admin call goes to its admin port.
# The package.json deploy scripts (external IPFS + public admin URL) are left
# as they are; this script reuses each package's own codegen/prepare steps.
#
# Usage:
#   scripts/deploy-k8s.sh <subgraph-dir> <subgraph-name> <target> [options]
#
#   <target>   a network from networks.json (e.g. beam, beam-testnet), or
#              prepare | prepare:test for template-based packages
#
# Options:
#   --pod <name>        graph-node deployment to deploy to (default: graph-node;
#                       graph-node-archive for the archive indexer)
#   --manifest <file>   manifest to deploy (default: subgraph.yaml)
#   --pre "<cmd>"       command to run in the package before deploying
#   --label <label>     version label (default: git-<short commit>)
#   --allow-dirty       deploy even if the package has uncommitted changes
#   --build-only        codegen, prepare and build only; no cluster access
#
# Examples:
#   scripts/deploy-k8s.sh validator-manager pos beam
#   scripts/deploy-k8s.sh validator-manager pos-testnet beam-testnet
#   scripts/deploy-k8s.sh uniswap-v2 beamswap-testnet prepare:test
#   scripts/deploy-k8s.sh validator-manager pos-archive beam --pod graph-node-archive \
#     --pre "yarn manifest:archive" --manifest subgraph.archive.yaml
#
# Requires Node from .nvmrc and, unless --build-only, kubectl access to the
# cluster (current context).
set -euo pipefail

NAMESPACE=${NAMESPACE:-prod}
ADMIN_PORT=${ADMIN_PORT:-18020}
IPFS_PORT=${IPFS_PORT:-15001}
STATUS_PORT=${STATUS_PORT:-18030}

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ $# -ge 3 ] || usage
dir=$1 name=$2 target=$3
shift 3
pod=graph-node manifest=subgraph.yaml pre="" label="" allow_dirty=0 build_only=0
while [ $# -gt 0 ]; do
  case $1 in
    --pod) pod=$2; shift 2 ;;
    --manifest) manifest=$2; shift 2 ;;
    --pre) pre=$2; shift 2 ;;
    --label) label=$2; shift 2 ;;
    --allow-dirty) allow_dirty=1; shift ;;
    --build-only) build_only=1; shift ;;
    *) usage ;;
  esac
done

root=$(cd "$(dirname "$0")/.." && pwd)
pkg=$root/subgraphs/$dir
[ -f "$pkg/package.json" ] || { echo "no such subgraph package: subgraphs/$dir" >&2; exit 1; }

# Deploy only committed code, so every deployment can be rebuilt from git.
if [ "$allow_dirty" = 0 ] && [ -n "$(git -C "$root" status --porcelain -- "subgraphs/$dir")" ]; then
  echo "subgraphs/$dir has uncommitted changes; commit them or pass --allow-dirty" >&2
  exit 1
fi
commit=$(git -C "$root" rev-parse --short HEAD)
label=${label:-git-$commit}

want_node=$(cat "$root/.nvmrc" 2>/dev/null || true)
node_major=$(node -p 'process.versions.node.split(".")[0]')
if [ "$want_node" = "lts/iron" ] && [ "$node_major" != 20 ]; then
  echo "Node $node_major in use; this repo builds with Node 20 (.nvmrc). Run: nvm use" >&2
  exit 1
fi

graph=$pkg/node_modules/.bin/graph
[ -x "$graph" ] || graph=$root/node_modules/.bin/graph

restore() {
  # The build rewrites subgraph.yaml for the chosen network; put it back.
  [ "$allow_dirty" = 1 ] || git -C "$root" checkout -q -- "subgraphs/$dir"
}
trap restore EXIT

cd "$pkg"
yarn -s codegen
case $target in
  prepare | prepare:test) yarn -s "$target"; net_args=() ;;
  *) net_args=(--network "$target") ;;
esac
[ -z "$pre" ] || eval "$pre"

if [ "$build_only" = 1 ]; then
  "$graph" build "$manifest" ${net_args[@]+"${net_args[@]}"}
  exit
fi

echo "context: $(kubectl config current-context)  namespace: $NAMESPACE  pod: deploy/$pod"
echo "subgraph: $name  package: subgraphs/$dir  target: $target  commit: $commit  label: $label"

kubectl -n "$NAMESPACE" port-forward "deploy/$pod" \
  "$ADMIN_PORT:8020" "$IPFS_PORT:5001" "$STATUS_PORT:8030" >/dev/null 2>&1 &
pf=$!
trap 'kill "$pf" 2>/dev/null || true; restore' EXIT
for _ in $(seq 1 30); do
  curl -s -o /dev/null -X POST "http://127.0.0.1:$IPFS_PORT/api/v0/version" && break
  sleep 1
done
curl -s -o /dev/null -X POST "http://127.0.0.1:$IPFS_PORT/api/v0/version" ||
  { echo "port-forward to deploy/$pod failed" >&2; exit 1; }

out=$("$graph" create "$name" --node "http://127.0.0.1:$ADMIN_PORT" 2>&1) ||
  grep -q "already exists" <<<"$out" || { echo "$out" >&2; exit 1; }

"$graph" deploy "$name" "$manifest" \
  --node "http://127.0.0.1:$ADMIN_PORT" --ipfs "http://127.0.0.1:$IPFS_PORT" \
  ${net_args[@]+"${net_args[@]}"} --version-label "$label" | tee /dev/stderr |
  sed 's/\x1b\[[0-9;]*m//g' | grep -oE 'Build completed: Qm[1-9A-Za-z]{44}' |
  awk '{print $3}' > "${TMPDIR:-/tmp}/deploy-k8s.$$"
hash=$(cat "${TMPDIR:-/tmp}/deploy-k8s.$$"); rm -f "${TMPDIR:-/tmp}/deploy-k8s.$$"
[ -n "$hash" ] || { echo "deploy did not report a deployment hash" >&2; exit 1; }

# Show where the deployment landed and its state.
curl -s -H 'content-type: application/json' \
  -d "{\"query\":\"{indexingStatuses(subgraphs:[\\\"$hash\\\"]){subgraph node health synced chains{latestBlock{number} chainHeadBlock{number}}}}\"}" \
  "http://127.0.0.1:$STATUS_PORT/graphql"
echo
