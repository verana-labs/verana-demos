#!/usr/bin/env bash
# =============================================================================
# ecs.sh — Helpers of the OPTIONAL private ECS Ecosystem (workflow 0)
# =============================================================================
#
# Source after common/common.sh. See ecs-ecosystem/config.env for when a branch
# runs its own ECS Ecosystem instead of the shared one.
#
# =============================================================================

# Print the id of the credential schema of an Ecosystem whose JSON Schema
# carries the given title, or nothing.
# Usage: ecs_schema_id <ecosystem_id> <title>
ecs_schema_id() {
  veranad query cs list-schemas --ecosystem_id "$1" --node "$NODE_RPC" --output json 2>/dev/null \
    | jq -r --arg title "$2" '(.schemas // [])[]
        | select((.json_schema | fromjson | .title) == $title) | .id' | head -1
}

# Print the id of the ECOSYSTEM (root) participant a DID holds on a schema, or nothing.
# Usage: ecs_root_id <schema_id> <did>
ecs_root_id() {
  veranad query pp list-participants --schema-id "$1" --role "$PP_ROLE_ECOSYSTEM" --node "$NODE_RPC" --output json 2>/dev/null \
    | jq -r --arg did "$2" '(.participants // [])[]
        | select(.did == $did and .revoked == null and .slashed == null) | .id' | head -1
}

# Create an ECS credential schema and its root participant when they are
# missing. Expects CORPORATION, ECOSYSTEM_ID and ECS_ECOSYSTEM_DID.
# Usage: ensure_ecs_schema <title> <schema_url> <issuer_mode> <verifier_mode> <holder_mode>
ensure_ecs_schema() {
  local title=$1 url=$2 issuer_mode=$3 verifier_mode=$4 holder_mode=$5
  local schema_id schema_json root_id

  schema_id=$(ecs_schema_id "$ECOSYSTEM_ID" "$title")
  if [ -n "$schema_id" ]; then
    ok "$title schema exists: id=$schema_id"
  else
    schema_json=$(download_schema "$url")
    if [ -z "$schema_json" ]; then
      err "Could not download the $title schema from $url"
      return 1
    fi
    schema_id=$(create_credential_schema "$CORPORATION" "$ECOSYSTEM_ID" "$schema_json" \
      "$issuer_mode" "$verifier_mode" "$holder_mode") || return 1
  fi

  root_id=$(ecs_root_id "$schema_id" "$ECS_ECOSYSTEM_DID")
  if [ -n "$root_id" ]; then
    ok "$title root participant exists: id=$root_id"
  else
    create_root_participant "$CORPORATION" "$schema_id" "$ECS_ECOSYSTEM_DID" > /dev/null || return 1
  fi
}

# Render a deployment.yaml template into Helm values.
# Usage: render_deployment <template> <corporation_id> <ecs_ecosystem_did> <out_prefix>
# Writes <out_prefix>.yaml (resolved) and <out_prefix>.values.yaml (Helm values).
render_deployment() {
  local template=$1 corporation_id=$2 ecs_did=$3 out=$4
  sed -e "s/__NETWORK__/${NETWORK}/g" -e "s/__VS_NAME__/${VS_NAME}/g" \
    -e "s/__CORPORATION_ID__/${corporation_id}/g" \
    -e "s#__ECS_ECOSYSTEM_DID__#${ecs_did}#g" \
    "$template" > "${out}.yaml"
  yq 'del(.chartSource, .chartVersion)' "${out}.yaml" > "${out}.values.yaml"
}

# Install or upgrade a rendered deployment. A changed value restarts the pod.
# Usage: helm_deploy <out_prefix>
helm_deploy() {
  local out=$1
  local release chart version
  release=$(yq '.name' "${out}.yaml")
  chart=$(yq '.chartSource' "${out}.yaml")
  version=$(yq '.chartVersion' "${out}.yaml")
  log "Deploying $release ($chart@$version) to $CHART_NAMESPACE..."
  helm upgrade --install "$release" "$chart" \
    --version "$version" \
    --namespace "$CHART_NAMESPACE" --create-namespace \
    --values "${out}.values.yaml" \
    --wait --timeout 300s
}

# Read an agent's DID through a port-forward of its admin API. Unlike the public
# did.jsonl, this does not wait for the ingress certificate of a new host.
# Usage: read_agent_did <release> <local_port>
read_agent_did() {
  local release=$1 port=$2
  local pf_pid did="" i
  # Not deployed yet: there is no DID to read.
  kubectl -n "$CHART_NAMESPACE" get svc "$release" > /dev/null 2>&1 || return 1
  kubectl -n "$CHART_NAMESPACE" port-forward "svc/$release" "${port}:3000" > /dev/null 2>&1 &
  pf_pid=$!
  for i in $(seq 1 30); do
    did=$(curl -sf --max-time 2 "http://localhost:${port}/v2/agent/info" 2>/dev/null | jq -r '.did // empty' 2>/dev/null || true)
    [ -n "$did" ] && break
    sleep 2
  done
  kill "$pf_pid" 2>/dev/null || true
  if [ -z "$did" ]; then
    err "Could not read the DID of $release" >&2
    return 1
  fi
  echo "$did"
}
