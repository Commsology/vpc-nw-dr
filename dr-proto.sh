#!/usr/bin/env bash
# dr-proto.sh — Same-CIDR active/passive DR prototype on IBM Cloud
#
# v2 architecture: laptop OpenVPN → Classic Infrastructure VSI → TGW Local
# → VPC; a third TGW (Global) connects the two regional VPCs cross-region.
# Same-IP DR is demonstrated by /32 longest-prefix-match advertisement and
# prefix filters on the two local gateways.
#
# Subcommands:
#   build-network | test-network | build-dr | scenario <1|2|3> | test |
#   demo | failover [prod|dr] | status | teardown-dr | teardown-network | teardown
#
# Discovery is by name + tag — no state file. Tag is "dr-proto".

set -euo pipefail

# ============================================================================
# Constants
# ============================================================================
if [ -f "${PWD}/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "${PWD}/.env"
  set +a
fi

PROJECT="${PROJECT:-dr-proto}"
TAG="${TAG:-$PROJECT}"
RG_NAME="${RG_NAME:-${PROJECT}-rg}"

REGION_PROD="${REGION_PROD:-eu-de}"
ZONE_PROD="${ZONE_PROD:-eu-de-1}"
REGION_DR="${REGION_DR:-eu-gb}"
ZONE_DR="${ZONE_DR:-eu-gb-1}"
# TGW Global must live in a region (eu-de for this proto). It routes globally,
# so the cross-region attachments terminate here.
TGW_LOCATION="${TGW_LOCATION:-$REGION_PROD}"

# Classic Infrastructure VSI (replaces v1's hub VPC + c2s VPN).
CLASSIC_DATACENTER="${CLASSIC_DATACENTER:-fra02}"
CLASSIC_VSI_NAME="${CLASSIC_VSI_NAME:-${PROJECT}-vpn}"
CLASSIC_DOMAIN="${CLASSIC_DOMAIN:-${PROJECT}.local}"
CLASSIC_VSI_FLAVOR="${CLASSIC_VSI_FLAVOR:-B1_1X4X25}"     # 1 vCPU, 4GB RAM, 25GB disk
CLASSIC_OS="${CLASSIC_OS:-UBUNTU_LATEST_64}"
CLASSIC_VPN_PORT="${CLASSIC_VPN_PORT:-1194}"
CLASSIC_VPN_PROTO="${CLASSIC_VPN_PROTO:-udp}"
CLASSIC_VPN_CLIENT_POOL="${CLASSIC_VPN_CLIENT_POOL:-10.8.0.0/24}"
CLASSIC_SSH_KEY_LABEL="${CLASSIC_SSH_KEY_LABEL:-${PROJECT}-key}"

# Test-design constants (deliberately non-production CIDRs).
readonly PROD_CIDR="10.50.10.0/24"
readonly PROD_REPL_CIDR="10.61.10.0/24"
readonly DR_REPL_CIDR="10.62.10.0/24"

readonly VSI_15_IP="10.50.10.15"
readonly VSI_20_IP="10.50.10.20"
readonly RMM_REPL_DR="10.62.10.5"

readonly VSI_PROFILE="cx2-2x4"
readonly IMAGE_NAME="ibm-ubuntu-24-04-4-minimal-amd64-2"
readonly DEFAULT_SSH_USER="ubuntu"

# RMM deployment mode: pretend | catalog | none
RMM_MODE="${RMM_MODE:-pretend}"

# Synthetic-dataset size on each prod VSI's /data volume (GiB). The churn
# generator rewrites ~5%/hr (scattered 1MB writes, fired by systemd timer
# every 5 min). See 02-tutorial.md, step 5.
CHURN_DATASET_GB="${CHURN_DATASET_GB:-10}"

# RackWare DR catalog tile (v7.4.14, paid/paygo). Only used if RMM_MODE=catalog.
readonly RMM_CATALOG_VERSION_CRN="crn:v1:bluemix:public:globalcatalog-collection:global::1082e7d2-5e2f-0a11-a3bc-f88a8e1931fc:version:aa282fc7-58ae-4be3-ad36-0ed68c20cc56-global/2e0e2dc6-a1bf-46b2-9708-116069883bda-global"
readonly RMM_CATALOG_PLAN_CRN="crn:v1:bluemix:public:globalcatalog-collection:global::1082e7d2-5e2f-0a11-a3bc-f88a8e1931fc:plan:sw.1082e7d2-5e2f-0a11-a3bc-f88a8e1931fc.e9b03c92-4756-477d-a91c-732254b136bc-global"
readonly RMM_CATALOG_PROFILE="mx3d-2x20"
readonly RMM_CATALOG_BOOT_GB=100

# TGWs: 1 Global + 2 Local. We keep the v1 name `dr-proto-tgw` as the Global
# (it already exists with routing=global; ensure_tgw_global verifies on reuse).
TGW_GLOBAL_NAME="${TGW_GLOBAL_NAME:-${PROJECT}-tgw}"
TGW_LOCAL_PROD_NAME="${TGW_LOCAL_PROD_NAME:-${PROJECT}-tgw-local-prod}"
TGW_LOCAL_DR_NAME="${TGW_LOCAL_DR_NAME:-${PROJECT}-tgw-local-dr}"

# TGW connection names — env-overridable so a rebuild can avoid colliding
# with leftover zombie connections on a reused TGW.
CONN_VPC_PROD_GLOBAL="${CONN_VPC_PROD_GLOBAL:-${PROJECT}-conn-prod}"
CONN_VPC_DR_GLOBAL="${CONN_VPC_DR_GLOBAL:-${PROJECT}-conn-dr}"
CONN_VPC_PROD_LOCAL="${CONN_VPC_PROD_LOCAL:-${PROJECT}-conn-vpc-prod-local}"
CONN_VPC_DR_LOCAL="${CONN_VPC_DR_LOCAL:-${PROJECT}-conn-vpc-dr-local}"
CONN_CLASSIC_LOCAL_PROD="${CONN_CLASSIC_LOCAL_PROD:-${PROJECT}-conn-classic-prod}"
CONN_CLASSIC_LOCAL_DR="${CONN_CLASSIC_LOCAL_DR:-${PROJECT}-conn-classic-dr}"

readonly KEY_NAME="${PROJECT}-key"
readonly KEY_DIR="${PWD}/.dr-proto"
readonly KEY_PATH="${KEY_DIR}/${KEY_NAME}"

# VPC-side resource names.
readonly VPC_PROD="${PROJECT}-vpc-prod"
readonly VPC_DR="${PROJECT}-vpc-dr"
readonly SUBNET_PROD="${PROJECT}-prod-subnet"            # prod-plane (T2)
readonly SUBNET_PROD_REPL="${PROJECT}-prod-repl-subnet"
readonly SUBNET_DR="${PROJECT}-dr-subnet"                # prod-plane (T2)
readonly SUBNET_DR_REPL="${PROJECT}-dr-repl-subnet"
readonly SG_PROD="${PROJECT}-prod-sg"
readonly SG_PROD_REPL="${PROJECT}-prod-repl-sg"
readonly SG_DR="${PROJECT}-dr-sg"
readonly SG_DR_REPL="${PROJECT}-dr-repl-sg"
readonly VSI_PROD_15="${PROJECT}-vsi-prod-15"
readonly VSI_PROD_20="${PROJECT}-vsi-prod-20"
readonly VSI_PROD_REPL_15="${PROJECT}-vsi-prod-repl-15"
readonly VSI_DR_15="${PROJECT}-vsi-dr-15"
readonly VSI_DR_20="${PROJECT}-vsi-dr-20"
readonly VSI_DR_REPL_15="${PROJECT}-vsi-dr-repl-15"
readonly VSI_RMM="${PROJECT}-vsi-pretend-rmm"
readonly T1_VSI_REPL_PROD_IP="10.61.10.4"
readonly T1_VSI_REPL_DR_IP="10.62.10.4"
# Mgmt-plane IPs for the dual-NIC test VSIs (spec §5.1).
readonly VSI_PROD_15_MGMT_IP="10.61.10.15"
readonly VSI_PROD_20_MGMT_IP="10.61.10.20"
readonly VSI_DR_15_MGMT_IP="10.62.10.15"
readonly VSI_DR_20_MGMT_IP="10.62.10.20"

# .ovpn lives at project root so GUI clients that can't traverse hidden dirs
# can find it. SCP'd off the Classic VSI by download_ovpn_config_classic.
readonly OVPN_PATH="${PWD}/${PROJECT}-client.ovpn"

# Classic VSI MASQUERADEs the VPN client pool to its private IP before
# traffic crosses TGW Local. So inbound traffic into the VPC SGs has source
# = Classic private CIDR. 10.0.0.0/8 covers all Classic backend addressing.
readonly CLASSIC_PRIVATE_CIDR="10.0.0.0/8"


# ============================================================================
# Output helpers
# ============================================================================
_color() {
  [ -t 2 ] && printf "\033[%sm" "$1" >&2 || true
}
log()   { _color "0;36"; printf "[%s] " "$(date +%H:%M:%S)" >&2; _color 0; echo "$*" >&2; }
step()  { _color "1;33"; echo >&2; echo "==> $*" >&2; _color 0; }
ok()    { _color "0;32"; echo "  ✓ $*" >&2; _color 0; }
warn()  { _color "0;33"; echo "  ! $*" >&2; _color 0; }
die()   { _color "1;31"; echo "ERROR: $*" >&2; _color 0; exit 1; }

# ============================================================================
# IBM Cloud session
# ============================================================================
require_cli() {
  command -v ibmcloud >/dev/null || die "ibmcloud CLI not found"
  command -v jq >/dev/null || die "jq not found"
  ibmcloud is help >/dev/null 2>&1 || die "ibmcloud 'is' plugin not installed"
  ibmcloud tg help >/dev/null 2>&1 || die "ibmcloud 'tg' plugin not installed"
  ibmcloud sl help >/dev/null 2>&1 || die "ibmcloud 'sl' (Classic) plugin not installed — install: ibmcloud plugin install sl"
}

target_region() {
  local r="$1"
  ibmcloud target -r "$r" >/dev/null 2>&1 || die "Failed to target region $r"
}

tag_crn() {
  local crn="$1"
  ibmcloud resource tag-attach --resource-id "$crn" --tag-names "$TAG" --tag-type user >/dev/null 2>&1 || \
    warn "tag-attach failed for $crn (continuing)"
}

# ============================================================================
# Resource group
# ============================================================================
get_rg_id() {
  ibmcloud resource group "$RG_NAME" --output json 2>/dev/null | \
    jq -r 'if type=="array" then .[0].id else .id end' 2>/dev/null
}

ensure_rg() {
  step "Resource group: $RG_NAME"
  local id; id=$(get_rg_id)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "exists: $id"
  else
    log "creating $RG_NAME"
    ibmcloud resource group-create "$RG_NAME" >/dev/null
    id=$(get_rg_id)
    ok "created: $id"
  fi
  echo "$id"
}

# ============================================================================
# SSH keys — VPC store
# ============================================================================
ensure_ssh_key_local() {
  mkdir -p "$KEY_DIR"
  if [ ! -f "$KEY_PATH" ]; then
    log "generating SSH keypair at $KEY_PATH"
    ssh-keygen -t ed25519 -N "" -f "$KEY_PATH" -C "${PROJECT}@$(hostname)" >/dev/null
    ok "keypair generated"
  fi
}

ensure_ssh_key_region() {
  local region="$1" rg_id="$2"
  target_region "$region"
  if ibmcloud is key "$KEY_NAME" >/dev/null 2>&1; then
    ok "ssh key '$KEY_NAME' present in $region"
  else
    log "registering ssh key in $region"
    ibmcloud is key-create "$KEY_NAME" "@${KEY_PATH}.pub" --key-type ed25519 \
      --resource-group-id "$rg_id" --output json >/dev/null
    ok "ssh key registered in $region"
  fi
}

get_ssh_key_id() {
  local region="$1"
  target_region "$region"
  ibmcloud is key "$KEY_NAME" --output json 2>/dev/null | jq -r '.id'
}

# ============================================================================
# SSH keys — Classic Infrastructure store (separate from VPC)
# ============================================================================
ensure_classic_ssh_key() {
  # `sl security sshkey-list` only supports table output (no --output json).
  # Columns are: ID label fingerprint note — column 2 is the label.
  local label="$CLASSIC_SSH_KEY_LABEL"
  local existing
  existing=$(ibmcloud sl security sshkey-list 2>/dev/null | \
    awk -v l="$label" 'NR>1 && $2==l {print $1; exit}')
  if [ -n "$existing" ]; then
    ok "classic ssh key $label exists: $existing"
    echo "$existing"
    return 0
  fi
  log "registering classic ssh key $label"
  local id
  id=$(ibmcloud sl security sshkey-add "$label" --in-file "${KEY_PATH}.pub" --output json 2>/dev/null | jq -r '.id // empty')
  if [ -z "$id" ]; then
    die "failed to register classic ssh key (manual: ibmcloud sl security sshkey-add $label --in-file ${KEY_PATH}.pub)"
  fi
  ok "classic key registered: $id"
  echo "$id"
}

# ============================================================================
# Transit Gateways — 1 Global + 2 Local
# ============================================================================
get_tgw_id_by_name() {
  local name="$1"
  ibmcloud tg gateways --output json 2>/dev/null | \
    jq -r --arg n "$name" '.[] | select(.name==$n) | .id' | head -1
}

_create_tgw() {
  # Wraps tg gateway-create with error surfacing. The CLI emits non-JSON
  # ("FAILED\nError code: ...") on failure even with --output json, which
  # would silently produce an empty id and trip a 5-minute wait timeout
  # downstream. Capture stderr+stdout and validate before returning.
  local name="$1" location="$2" routing="$3" rg_id="$4"
  local out
  out=$(ibmcloud tg gateway-create --name "$name" --location "$location" \
    --routing "$routing" --resource-group-id "$rg_id" --output json 2>&1)
  local id
  id=$(echo "$out" | jq -r '.id' 2>/dev/null || true)
  if [ -z "$id" ] || [ "$id" = "null" ]; then
    warn "gateway-create raw output: $out"
    die "failed to create TGW '$name' in $location (routing=$routing)"
  fi
  echo "$id"
}

ensure_tgw_global() {
  local rg_id="$1"
  step "TGW Global: $TGW_GLOBAL_NAME"
  local id; id=$(get_tgw_id_by_name "$TGW_GLOBAL_NAME")
  if [ -n "$id" ]; then
    local global; global=$(ibmcloud tg gateway "$id" --output json 2>/dev/null | jq -r '.global')
    [ "$global" != "true" ] && die "TGW $TGW_GLOBAL_NAME exists but routing=$global (need global)"
    ok "exists: $id (global)"
  else
    log "creating TGW Global in $TGW_LOCATION"
    id=$(_create_tgw "$TGW_GLOBAL_NAME" "$TGW_LOCATION" global "$rg_id")
    ok "created: $id"
    wait_tgw_available "$id"
    tag_crn "$(ibmcloud tg gateway "$id" --output json | jq -r '.crn')"
  fi
  echo "$id"
}

ensure_tgw_local() {
  local name="$1" location="$2" rg_id="$3"
  step "TGW Local: $name ($location)"
  local id; id=$(get_tgw_id_by_name "$name")
  if [ -n "$id" ]; then
    ok "exists: $id"
  else
    log "creating TGW Local in $location"
    id=$(_create_tgw "$name" "$location" local "$rg_id")
    ok "created: $id"
    wait_tgw_available "$id"
    tag_crn "$(ibmcloud tg gateway "$id" --output json | jq -r '.crn')"
  fi
  echo "$id"
}

wait_tgw_available() {
  local id="$1" tries=0
  while [ $tries -lt 60 ]; do
    local status; status=$(ibmcloud tg gateway "$id" --output json 2>/dev/null | jq -r '.status')
    [ "$status" = "available" ] && return 0
    sleep 5
    tries=$((tries+1))
  done
  die "TGW $id did not reach 'available' in 5 minutes"
}

# ============================================================================
# VPCs, address prefixes, subnets, PGW
# ============================================================================
get_vpc_id() {
  local region="$1" name="$2"
  target_region "$region"
  ibmcloud is vpc "$name" --output json 2>/dev/null | jq -r '.id'
}

ensure_vpc() {
  local region="$1" name="$2" rg_id="$3"
  target_region "$region"
  local id; id=$(get_vpc_id "$region" "$name" || true)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "vpc $name exists in $region: $id"
  else
    log "creating vpc $name in $region"
    id=$(ibmcloud is vpc-create "$name" --resource-group-id "$rg_id" \
      --address-prefix-management manual --output json | jq -r '.id')
    ok "created: $id"
    tag_crn "$(ibmcloud is vpc "$id" --output json | jq -r '.crn')"
  fi
  rename_vpc_defaults "$region" "$id" "$name"
  echo "$id"
}

# Rename the VPC's auto-created default routing table, network ACL, and
# security group from their random-word names (e.g. 'coconut-vertebrae-...')
# to predictable, dr-proto-prefixed ones. Tag is derived from the VPC name
# (the part after the last '-vpc-'), e.g. 'dr-proto-vpc-prod' → 'prod'.
rename_vpc_defaults() {
  local region="$1" vpc_id="$2" vpc_name="$3"
  target_region "$region"
  local tag="${vpc_name##*-vpc-}"
  local desired_rt="${PROJECT}-${tag}-default-rt"
  local desired_acl="${PROJECT}-${tag}-default-acl"
  local desired_sg="${PROJECT}-${tag}-default-sg"
  local v rt_id acl_id sg_id cur_rt cur_acl cur_sg
  v=$(ibmcloud is vpc "$vpc_id" --output json 2>/dev/null)
  rt_id=$(echo "$v" | jq -r '.default_routing_table.id')
  acl_id=$(echo "$v" | jq -r '.default_network_acl.id')
  sg_id=$(echo "$v" | jq -r '.default_security_group.id')
  cur_rt=$(echo "$v"  | jq -r '.default_routing_table.name')
  cur_acl=$(echo "$v" | jq -r '.default_network_acl.name')
  cur_sg=$(echo "$v"  | jq -r '.default_security_group.name')
  if [ "$cur_rt" != "$desired_rt" ]; then
    ibmcloud is vpc-routing-table-update "$vpc_id" "$rt_id" --name "$desired_rt" >/dev/null 2>&1 \
      && ok "default RT  renamed: $cur_rt → $desired_rt"
  fi
  if [ "$cur_acl" != "$desired_acl" ]; then
    ibmcloud is network-acl-update "$acl_id" --name "$desired_acl" >/dev/null 2>&1 \
      && ok "default ACL renamed: $cur_acl → $desired_acl"
  fi
  if [ "$cur_sg" != "$desired_sg" ]; then
    ibmcloud is security-group-update "$sg_id" --vpc "$vpc_id" --name "$desired_sg" >/dev/null 2>&1 \
      && ok "default SG  renamed: $cur_sg → $desired_sg"
  fi
}

ensure_address_prefix() {
  local region="$1" vpc_id="$2" zone="$3" cidr="$4"
  target_region "$region"
  local existing
  existing=$(ibmcloud is vpc-address-prefixes "$vpc_id" --output json 2>/dev/null | \
    jq -r --arg c "$cidr" --arg z "$zone" '.[] | select(.cidr==$c and .zone.name==$z) | .id' | head -1)
  if [ -n "$existing" ]; then
    ok "address-prefix $cidr present"
  else
    log "creating address-prefix $cidr in $zone"
    ibmcloud is vpc-address-prefix-create "${PROJECT}-pfx-${cidr//[\/.]/-}" "$vpc_id" \
      "$zone" "$cidr" --output json >/dev/null
    ok "created"
  fi
}

ensure_pgw() {
  local region="$1" vpc_id="$2" name="$3" zone="$4" rg_id="$5"
  target_region "$region"
  local id
  id=$(ibmcloud is public-gateway "$name" --vpc "$vpc_id" --output json 2>/dev/null | jq -r '.id')
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "pgw $name exists: $id"
  else
    log "creating pgw $name in $zone"
    id=$(ibmcloud is public-gateway-create "$name" "$vpc_id" "$zone" \
      --resource-group-id "$rg_id" --output json | jq -r '.id')
    ok "created: $id"
    tag_crn "$(ibmcloud is public-gateway "$id" --output json | jq -r '.crn')"
  fi
  echo "$id"
}

attach_pgw_to_subnet() {
  local region="$1" subnet_id="$2" pgw_id="$3"
  target_region "$region"
  local cur
  cur=$(ibmcloud is subnet "$subnet_id" --output json 2>/dev/null | jq -r '.public_gateway.id // empty')
  if [ "$cur" = "$pgw_id" ]; then
    ok "subnet already attached to pgw"
    return
  fi
  log "attaching pgw to subnet"
  ibmcloud is subnet-update "$subnet_id" --pgw "$pgw_id" >/dev/null
  ok "attached"
}

ensure_subnet() {
  local region="$1" vpc_id="$2" name="$3" zone="$4" cidr="$5" rg_id="$6"
  target_region "$region"
  local id; id=$(ibmcloud is subnet "$name" --vpc "$vpc_id" --output json 2>/dev/null | jq -r '.id')
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "subnet $name exists: $id"
  else
    log "creating subnet $name ($cidr in $zone)"
    id=$(ibmcloud is subnet-create "$name" "$vpc_id" --zone "$zone" \
      --ipv4-cidr-block "$cidr" --resource-group-id "$rg_id" --output json | jq -r '.id')
    ok "created: $id"
    tag_crn "$(ibmcloud is subnet "$id" --output json | jq -r '.crn')"
  fi
  echo "$id"
}

# ============================================================================
# Security groups
# ============================================================================
ensure_sg() {
  local region="$1" vpc_id="$2" name="$3" rg_id="$4"
  target_region "$region"
  local id; id=$(ibmcloud is security-group "$name" --vpc "$vpc_id" --output json 2>/dev/null | jq -r '.id')
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "sg $name exists: $id"
  else
    log "creating sg $name"
    id=$(ibmcloud is security-group-create "$name" "$vpc_id" \
      --resource-group-id "$rg_id" --output json | jq -r '.id')
    ok "created: $id"
    tag_crn "$(ibmcloud is security-group "$id" --output json | jq -r '.crn')"
  fi
  echo "$id"
}

# Add an SG inbound rule, idempotent.
add_sg_rule() {
  local region="$1" sg_id="$2" proto="$3" remote_cidr="$4" port_min="${5:-}" port_max="${6:-}"
  target_region "$region"
  local exists
  exists=$(ibmcloud is security-group-rules "$sg_id" --output json 2>/dev/null | \
    jq -r --arg p "$proto" --arg c "$remote_cidr" --arg pm "$port_min" '
      .[] | select(.direction=="inbound" and (.protocol==$p) and ((.remote.cidr_block // .remote.address // "")==$c)
                   and (((.port_min|tostring)==$pm) or $pm=="")) | .id' | head -1)
  if [ -n "$exists" ]; then return 0; fi
  if [ "$proto" = "icmp" ]; then
    ibmcloud is security-group-rule-add "$sg_id" inbound icmp --remote "$remote_cidr" >/dev/null
  elif [ -n "$port_min" ]; then
    ibmcloud is security-group-rule-add "$sg_id" inbound "$proto" --remote "$remote_cidr" \
      --port-min "$port_min" --port-max "${port_max:-$port_min}" >/dev/null
  else
    ibmcloud is security-group-rule-add "$sg_id" inbound "$proto" --remote "$remote_cidr" >/dev/null
  fi
}

add_sg_outbound_default() {
  local region="$1" sg_id="$2"
  target_region "$region"
  if ! ibmcloud is security-group-rules "$sg_id" --output json 2>/dev/null | \
      jq -e '.[]|select(.direction=="outbound")' >/dev/null; then
    ibmcloud is security-group-rule-add "$sg_id" outbound all --remote 0.0.0.0/0 >/dev/null
  fi
}

# ============================================================================
# VSIs (cloud-init runs a banner http server on port 80)
# ============================================================================
get_image_id() {
  local region="$1"
  target_region "$region"
  ibmcloud is image "$IMAGE_NAME" --output json 2>/dev/null | jq -r '.id'
}

build_user_data() {
  local label="$1"
  local churn_mode="${2:-off}"
  local mgmt_cidr="${3:-}"
  local peer_mgmt_cidr="${4:-}"
  local mgmt_gateway="${5:-}"
  cat <<EOF
#cloud-config
write_files:
  - path: /etc/motd
    content: |
      ============================================
       VSI: ${label}
      ============================================
  - path: /opt/banner/index.html
    content: |
      ${label}
  - path: /etc/systemd/system/banner.service
    content: |
      [Unit]
      Description=DR-proto banner HTTP server
      After=network-online.target
      Wants=network-online.target
      [Service]
      ExecStart=/usr/bin/python3 -m http.server 80 --directory /opt/banner --bind 0.0.0.0
      Restart=always
      [Install]
      WantedBy=multi-user.target
EOF
  if [ -n "$mgmt_cidr" ] && [ -n "$peer_mgmt_cidr" ] && [ -n "$mgmt_gateway" ]; then
    cat <<EOF
  - path: /usr/local/sbin/dr-proto-dualnic-setup.sh
    permissions: '0755'
    content: |
      #!/bin/bash
      # Dual-NIC bring-up: discover both NICs, write a MAC-matched netplan,
      # apply source-based routing, set rp_filter=2, touch ready sentinel.
      set -euo pipefail
      PROD_CIDR="${PROD_CIDR}"
      MGMT_CIDR="${mgmt_cidr}"
      PEER_MGMT_CIDR="${peer_mgmt_cidr}"
      MGMT_GATEWAY="${mgmt_gateway}"

      mkdir -p /etc/dr-proto

      # Wait up to 60s for the primary NIC to get a DHCP lease in PROD_CIDR.
      PROD_IFACE=""
      for try in \$(seq 1 30); do
        PROD_IFACE=\$(ip -4 -o addr show scope global 2>/dev/null \\
          | awk -v c="\$PROD_CIDR" 'BEGIN{
              split(c,a,"/"); split(a[1],b,".");
              prefix=b[1]"."b[2]"."b[3]"."
            }
            \$4 ~ "^"prefix { print \$2; exit }')
        [ -n "\$PROD_IFACE" ] && break
        sleep 2
      done
      [ -z "\$PROD_IFACE" ] && { echo "no NIC with IP in \$PROD_CIDR after 60s" >&2; exit 1; }

      # The mgmt NIC is the only other non-loopback interface. Assumes
      # exactly two VNIs — if a third NIC ever appears, this picks the
      # lexically-first non-prod one.
      MGMT_IFACE=\$(ls /sys/class/net | grep -v '^lo\$' | grep -v "^\${PROD_IFACE}\$" | head -1 || true)
      [ -z "\$MGMT_IFACE" ] && { echo "no second NIC found" >&2; exit 1; }

      PROD_MAC=\$(cat "/sys/class/net/\$PROD_IFACE/address")
      MGMT_MAC=\$(cat "/sys/class/net/\$MGMT_IFACE/address")

      # Register the custom routing table.
      mkdir -p /etc/iproute2/rt_tables.d
      cat > /etc/iproute2/rt_tables.d/dr-proto.conf <<'TBL'
      200 dr-mgmt
      TBL

      # Write the MAC-matched netplan.
      cat > /etc/netplan/99-dr-proto-dualnic.yaml <<NETPLAN
      network:
        version: 2
        renderer: networkd
        ethernets:
          nic-prod:
            match:
              macaddress: "\$PROD_MAC"
            set-name: nic-prod
            dhcp4: true
            dhcp4-overrides:
              use-routes: true
              route-metric: 100
          nic-mgmt:
            match:
              macaddress: "\$MGMT_MAC"
            set-name: nic-mgmt
            dhcp4: true
            dhcp4-overrides:
              use-routes: false
              route-metric: 200
            routes:
              - to: \$PEER_MGMT_CIDR
                via: \$MGMT_GATEWAY
              - to: default
                via: \$MGMT_GATEWAY
                table: 200
            routing-policy:
              - from: \$MGMT_CIDR
                table: 200
      NETPLAN
      chmod 600 /etc/netplan/99-dr-proto-dualnic.yaml

      # rp_filter loose mode on both NICs so asymmetric returns aren't dropped.
      cat > /etc/sysctl.d/99-dr-proto-rp.conf <<'SYS'
      net.ipv4.conf.all.rp_filter=2
      net.ipv4.conf.default.rp_filter=2
      net.ipv4.conf.nic-prod.rp_filter=2
      net.ipv4.conf.nic-mgmt.rp_filter=2
      SYS
      sysctl --system >/dev/null

      netplan generate
      netplan apply

      # Wait for both nic-prod and nic-mgmt to have addresses.
      for try in \$(seq 1 30); do
        PIP=\$(ip -4 -o addr show nic-prod 2>/dev/null | awk '{print \$4}' | head -1 || true)
        MIP=\$(ip -4 -o addr show nic-mgmt 2>/dev/null | awk '{print \$4}' | head -1 || true)
        [ -n "\$PIP" ] && [ -n "\$MIP" ] && break
        sleep 2
      done
      [ -z "\$PIP" ] && { echo "nic-prod has no IP after apply" >&2; ip addr; exit 1; }
      [ -z "\$MIP" ] && { echo "nic-mgmt has no IP after apply" >&2; ip addr; exit 1; }

      touch /etc/dr-proto/dualnic-ready
EOF
  fi
  if [ "$churn_mode" = "on" ]; then
    cat <<EOF
  - path: /usr/local/bin/dr-churn.sh
    permissions: '0755'
    content: |
      #!/bin/sh
      # Rewrites \$CHURN_MB random 1 MB blocks in /data/dataset.bin each firing.
      # Scattered offsets approximate real-world delta-replication workloads.
      set -eu
      DATASET=/data/dataset.bin
      TOTAL_MB=$((CHURN_DATASET_GB*1024))
      CHURN_MB=43
      LOG=/var/log/dr-churn.log
      [ -f "\$DATASET" ] || exit 0
      i=0
      while [ \$i -lt \$CHURN_MB ]; do
        OFFSET=\$(shuf -i 0-\$((TOTAL_MB-1)) -n 1)
        dd if=/dev/urandom of=\$DATASET bs=1M count=1 seek=\$OFFSET \\
           conv=notrunc,fdatasync status=none
        i=\$((i+1))
      done
      printf '%s churn_mb=%s scattered=1MB\n' "\$(date -Iseconds)" "\$CHURN_MB" >> \$LOG
  - path: /etc/systemd/system/dr-churn.service
    content: |
      [Unit]
      Description=DR-proto churn generator (scattered 1MB rewrites)
      ConditionPathExists=/data/dataset.bin
      [Service]
      Type=oneshot
      ExecStart=/usr/local/bin/dr-churn.sh
  - path: /etc/systemd/system/dr-churn.timer
    content: |
      [Unit]
      Description=Fire dr-churn every 5 minutes
      [Timer]
      OnBootSec=2min
      OnUnitActiveSec=5min
      Persistent=true
      [Install]
      WantedBy=timers.target
EOF
  fi
  cat <<EOF
runcmd:
  - mkdir -p /opt/banner
  - echo "${label}" > /opt/banner/index.html
  - systemctl daemon-reload
  - systemctl enable --now banner.service
EOF
  if [ -n "$mgmt_cidr" ] && [ -n "$peer_mgmt_cidr" ] && [ -n "$mgmt_gateway" ]; then
    cat <<EOF
  - /usr/local/sbin/dr-proto-dualnic-setup.sh
EOF
  fi
  if [ "$churn_mode" = "on" ]; then
    cat <<EOF
  - bash -c 'for i in \$(seq 1 12); do [ -b /dev/vdb ] && break; sleep 5; done'
  - bash -c 'blkid /dev/vdb >/dev/null 2>&1 || mkfs.ext4 -F /dev/vdb'
  - mkdir -p /data
  - bash -c 'grep -q "/dev/vdb /data" /etc/fstab || echo "/dev/vdb /data ext4 defaults 0 2" >> /etc/fstab'
  - mount -a
  - bash -c '[ -f /data/dataset.bin ] || dd if=/dev/urandom of=/data/dataset.bin bs=1M count=$((CHURN_DATASET_GB*1024)) status=progress conv=fdatasync'
  - systemctl enable --now dr-churn.timer
EOF
  fi
}

# Creates a single-NIC VSI via the modern VNI + PNAC API. Idempotent. See
# commit 7b60955 in handoffs/2026-05-12-session-summary.md for why this
# replaces the legacy --network-interface API.
ensure_vsi() {
  local region="$1" vpc_id="$2" name="$3" zone="$4" subnet_id="$5" sg_id="$6" \
        primary_ip="$7" key_id="$8" rg_id="$9" label="${10}" churn_mode="${11:-off}" \
        subnet_mgmt="${12:-}" sg_mgmt="${13:-}" ip_mgmt="${14:-}" peer_mgmt_cidr="${15:-}"
  local dualnic=0
  if [ -n "$subnet_mgmt" ] && [ -n "$sg_mgmt" ] && [ -n "$ip_mgmt" ] && [ -n "$peer_mgmt_cidr" ]; then
    dualnic=1
  fi
  target_region "$region"
  local id
  id=$(ibmcloud is instance "$name" --output json 2>/dev/null | jq -r '.id' || true)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "vsi $name exists: $id"
    echo "$id"
    return
  fi
  log "creating vsi $name (primary $primary_ip) via VNI + PNAC"
  local image_id ud_file vni_name vni_id orphan_vni
  image_id=$(get_image_id "$region")

  local mgmt_cidr="" mgmt_gateway=""
  if [ "$dualnic" = "1" ]; then
    target_region "$region"
    mgmt_cidr=$(ibmcloud is subnet "$subnet_mgmt" --output json 2>/dev/null | jq -r '.ipv4_cidr_block' || true)
    if [ -z "$mgmt_cidr" ] || [ "$mgmt_cidr" = "null" ]; then
      die "mgmt subnet $subnet_mgmt not found or has no CIDR — check subnet ID and region"
    fi
    # IBM Cloud VPC reserves .1 of every subnet as the implicit gateway.
    # /24-only — the .* strip is by octet, not by netmask.
    mgmt_gateway="${mgmt_cidr%.*}.1"
  fi

  ud_file=$(mktemp)
  if [ "$dualnic" = "1" ]; then
    build_user_data "$label" "$churn_mode" "$mgmt_cidr" "$peer_mgmt_cidr" "$mgmt_gateway" > "$ud_file"
  else
    build_user_data "$label" "$churn_mode" > "$ud_file"
  fi
  vni_name="${name}-pnac-vni"

  # Orphan-VNI cleanup: if a prior run died after VNI create but before VSI bind.
  orphan_vni=$(ibmcloud is vni "$vni_name" --output json 2>/dev/null | jq -r '.id' || true)
  if [ -n "$orphan_vni" ] && [ "$orphan_vni" != "null" ]; then
    log "removing orphan VNI $vni_name ($orphan_vni)"
    ibmcloud is vnid "$orphan_vni" --force --output json >/dev/null 2>&1 || true
    local poll=0
    while [ "$poll" -lt 12 ]; do
      ibmcloud is vni "$vni_name" --output json >/dev/null 2>&1 || break
      sleep 5; poll=$((poll+1))
    done
    [ "$poll" -ge 12 ] && die "orphan VNI $vni_name did not disappear after 60s"
  fi

  # Orphan secondary VNI cleanup (only when dual-NIC).
  local vni_mgmt_name="" orphan_mgmt
  if [ "$dualnic" = "1" ]; then
    vni_mgmt_name="${name}-mgmt-vni"
    orphan_mgmt=$(ibmcloud is vni "$vni_mgmt_name" --output json 2>/dev/null | jq -r '.id' || true)
    if [ -n "$orphan_mgmt" ] && [ "$orphan_mgmt" != "null" ]; then
      log "removing orphan mgmt VNI $vni_mgmt_name ($orphan_mgmt)"
      ibmcloud is vnid "$orphan_mgmt" --force --output json >/dev/null 2>&1 || true
      local poll_m=0
      while [ "$poll_m" -lt 12 ]; do
        ibmcloud is vni "$vni_mgmt_name" --output json >/dev/null 2>&1 || break
        sleep 5; poll_m=$((poll_m+1))
      done
      [ "$poll_m" -ge 12 ] && die "orphan mgmt VNI $vni_mgmt_name did not disappear after 60s"
    fi
  fi

  vni_id=$(ibmcloud is virtual-network-interface-create \
    --name "$vni_name" --subnet "$subnet_id" --vpc "$vpc_id" \
    --rip-address "$primary_ip" --rip-auto-delete true --rip-name "${name}-pnac-rip" \
    --sgs "$sg_id" --enable-infrastructure-nat true --allow-ip-spoofing false \
    --auto-delete false --resource-group-id "$rg_id" \
    --output json | jq -r '.id')
  if [ -z "$vni_id" ] || [ "$vni_id" = "null" ]; then
    rm -f "$ud_file"
    die "failed to create VNI $vni_name for vsi $name"
  fi

  local vni_mgmt_id=""
  if [ "$dualnic" = "1" ]; then
    vni_mgmt_id=$(ibmcloud is virtual-network-interface-create \
      --name "$vni_mgmt_name" --subnet "$subnet_mgmt" --vpc "$vpc_id" \
      --rip-address "$ip_mgmt" --rip-auto-delete true --rip-name "${name}-mgmt-rip" \
      --sgs "$sg_mgmt" --enable-infrastructure-nat true --allow-ip-spoofing false \
      --auto-delete false --resource-group-id "$rg_id" \
      --output json | jq -r '.id')
    if [ -z "$vni_mgmt_id" ] || [ "$vni_mgmt_id" = "null" ]; then
      rm -f "$ud_file"
      ibmcloud is vnid "$vni_id" --force --output json >/dev/null 2>&1 || true
      die "failed to create mgmt VNI $vni_mgmt_name for vsi $name"
    fi
  fi

  local na_arg=()
  if [ "$dualnic" = "1" ]; then
    local na_json
    na_json=$(jq -nc --arg n "${name}-mgmt-nac" --arg vid "$vni_mgmt_id" \
      '[{name:$n, virtual_network_interface:{id:$vid}}]')
    na_arg=(--network-attachments "$na_json")
  fi
  id=$(ibmcloud is instance-create "$name" "$vpc_id" "$zone" "$VSI_PROFILE" "$subnet_id" \
    --image "$image_id" --keys "$key_id" \
    --pnac-name "${name}-pnac" --pnac-vni "$vni_id" \
    "${na_arg[@]}" \
    --user-data "@$ud_file" --metadata-service true \
    --resource-group-id "$rg_id" \
    --output json | jq -r '.id')
  rm -f "$ud_file"
  if [ -z "$id" ] || [ "$id" = "null" ]; then
    warn "instance-create failed for $name — cleaning up orphan VNI(s)"
    ibmcloud is vnid "$vni_id" --force --output json >/dev/null 2>&1 || true
    [ -n "$vni_mgmt_id" ] && ibmcloud is vnid "$vni_mgmt_id" --force --output json >/dev/null 2>&1 || true
    die "failed to create vsi $name"
  fi

  # Flip VNI auto-delete=true now that it's bound. IBM rejects auto-delete=true
  # on an unbound VNI, so this can only happen post-bind.
  ibmcloud is virtual-network-interface-update "$vni_id" \
    --name "$vni_name" --auto-delete true --output json >/dev/null \
    || warn "could not set auto-delete=true on VNI $vni_name (teardown will need explicit cleanup)"

  if [ "$dualnic" = "1" ]; then
    ibmcloud is virtual-network-interface-update "$vni_mgmt_id" \
      --name "$vni_mgmt_name" --auto-delete true --output json >/dev/null \
      || warn "could not set auto-delete=true on mgmt VNI $vni_mgmt_name (teardown will need explicit cleanup)"
  fi

  if [ "$dualnic" = "1" ]; then
    ok "created: $id (vni-prod: $vni_id, vni-mgmt: $vni_mgmt_id)"
  else
    ok "created: $id (vni: $vni_id)"
  fi
  tag_crn "$(ibmcloud is instance "$id" --output json | jq -r '.crn')"
  echo "$id"
}

# Attach a synthetic-dataset data volume to a prod VSI for churn-rate demos.
# The volume is named "<instance>-churn" and uses auto_delete=true so teardown
# of the VSI also removes it — no extra cleanup needed.
ensure_churn_volume() {
  local region="$1" instance_name="$2" rg_id="$3"
  target_region "$region"

  local vol_name="${instance_name}-churn"
  local instance_id
  instance_id=$(ibmcloud is instance "$instance_name" --output json | jq -r '.id')
  if [ -z "$instance_id" ] || [ "$instance_id" = "null" ]; then
    die "ensure_churn_volume: instance $instance_name not found"
  fi

  local existing
  existing=$(ibmcloud is instance "$instance_id" --output json \
    | jq -r --arg n "$vol_name" '.volume_attachments[]? | select(.name==$n) | .id')
  if [ -n "$existing" ] && [ "$existing" != "null" ]; then
    ok "churn volume $vol_name already attached to $instance_name: $existing"
    return
  fi

  log "attaching ${CHURN_DATASET_GB} GB churn volume to $instance_name"
  ibmcloud is instance-volume-attachment-add "$vol_name" "$instance_id" \
    --new-volume-name "$vol_name" \
    --capacity "$CHURN_DATASET_GB" \
    --profile general-purpose \
    --auto-delete true \
    --output json >/dev/null \
    || die "failed to attach churn volume $vol_name to $instance_name"
  ok "attached: $vol_name (${CHURN_DATASET_GB} GiB)"
}

# Deploy the RackWare DR catalog tile (paid/paygo) — used only if RMM_MODE=catalog.
ensure_rmm_catalog_vsi() {
  local region="$1" vpc_id="$2" name="$3" zone="$4" subnet_id="$5" sg_id="$6" \
        primary_ip="$7" key_id="$8" rg_id="$9"
  target_region "$region"
  local id; id=$(ibmcloud is instance "$name" --output json 2>/dev/null | jq -r '.id')
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "rmm vsi $name exists: $id"
    echo "$id"
    return
  fi
  log "deploying RackWare DR catalog tile as $name (marketplace billing applies)"
  local boot_json
  boot_json=$(jq -nc --arg n "${name}-boot" --argjson c "$RMM_CATALOG_BOOT_GB" \
    '{volume:{name:$n, capacity:$c, profile:{name:"general-purpose"}}, delete_volume_on_instance_delete:true}')
  id=$(ibmcloud is instance-create "$name" "$vpc_id" "$zone" "$RMM_CATALOG_PROFILE" "$subnet_id" \
    --catalog-offering-version "$RMM_CATALOG_VERSION_CRN" \
    --catalog-offering-plan "$RMM_CATALOG_PLAN_CRN" \
    --keys "$key_id" --address "$primary_ip" --auto-delete true --ip-name "${name}-ip" \
    --sgs "$sg_id" --boot-volume "$boot_json" --enable-secure-boot false --metadata-service false \
    --resource-group-id "$rg_id" \
    --output json 2>&1 | tee /tmp/dr-proto-rmm-create.log | jq -r '.id' 2>/dev/null)
  if [ -z "$id" ] || [ "$id" = "null" ]; then
    warn "RMM catalog deploy failed — see /tmp/dr-proto-rmm-create.log"
    cat /tmp/dr-proto-rmm-create.log >&2
    die "rmm deploy failed"
  fi
  ok "deploying: $id"
  tag_crn "$(ibmcloud is instance "$id" --output json | jq -r '.crn')"
  echo "$id"
}

# ============================================================================
# Classic Infrastructure VSI (OpenVPN server + MASQUERADE to Classic fabric)
# ============================================================================
get_classic_vsi_id() {
  ibmcloud sl vs list --output json 2>/dev/null | \
    jq -r --arg n "$CLASSIC_VSI_NAME" '.[] | select(.hostname==$n) | .id' | head -1
}

get_classic_vsi_public_ip() {
  local id="$1"
  ibmcloud sl vs detail "$id" --output json 2>/dev/null | jq -r '.primaryIpAddress // empty'
}

get_classic_vsi_private_ip() {
  local id="$1"
  ibmcloud sl vs detail "$id" --output json 2>/dev/null | jq -r '.primaryBackendIpAddress // empty'
}

# cloud-init for the Classic VSI. Installs OpenVPN + easy-rsa, generates a
# self-signed CA + server cert + one client cert, writes a single client
# .ovpn file to /root/${PROJECT}-client.ovpn (operator SCPs it), enables IP
# forwarding + MASQUERADE so VPN-client traffic egresses via the Classic
# backend NIC (10.x) and reaches Classic's routing fabric → TGW Local → VPCs.
build_openvpn_userdata() {
  cat <<USERDATA
#cloud-config
package_update: true
packages:
  - openvpn
  - easy-rsa
  - iptables-persistent
write_files:
  - path: /etc/sysctl.d/99-${PROJECT}-forward.conf
    content: |
      net.ipv4.ip_forward = 1
  - path: /usr/local/sbin/${PROJECT}-openvpn-setup.sh
    permissions: '0755'
    content: |
      #!/bin/bash
      set -euo pipefail
      EASYRSA_DIR=/etc/openvpn/easy-rsa
      OVPN_OUT=/root/${PROJECT}-client.ovpn

      mkdir -p "\$EASYRSA_DIR"
      cp -r /usr/share/easy-rsa/* "\$EASYRSA_DIR/" 2>/dev/null || true

      cd "\$EASYRSA_DIR"
      # EASYRSA_REQ_CN must only be set for build-ca (build-server-full and
      # build-client-full take the CN from the positional name argument and
      # reject an external EASYRSA_REQ_CN with "Option conflict").
      export EASYRSA_BATCH=1
      ./easyrsa init-pki
      EASYRSA_REQ_CN=${PROJECT}-ca ./easyrsa build-ca nopass
      ./easyrsa build-server-full ${PROJECT}-server nopass
      ./easyrsa build-client-full ${PROJECT}-client nopass
      ./easyrsa gen-dh
      openvpn --genkey secret pki/ta.key

      mkdir -p /etc/openvpn/server
      cp pki/ca.crt /etc/openvpn/server/
      cp pki/issued/${PROJECT}-server.crt /etc/openvpn/server/
      cp pki/private/${PROJECT}-server.key /etc/openvpn/server/
      cp pki/dh.pem /etc/openvpn/server/
      cp pki/ta.key /etc/openvpn/server/

      cat > /etc/openvpn/server/server.conf <<CONF
      port ${CLASSIC_VPN_PORT}
      proto ${CLASSIC_VPN_PROTO}
      dev tun
      ca /etc/openvpn/server/ca.crt
      cert /etc/openvpn/server/${PROJECT}-server.crt
      key /etc/openvpn/server/${PROJECT}-server.key
      dh /etc/openvpn/server/dh.pem
      tls-auth /etc/openvpn/server/ta.key 0
      server ${CLASSIC_VPN_CLIENT_POOL%/*} 255.255.255.0
      ifconfig-pool-persist /var/log/openvpn/ipp.txt
      # Push only the prototype CIDRs so the laptop keeps its default route.
      push "route ${PROD_CIDR%/*} 255.255.255.0"
      push "route ${PROD_REPL_CIDR%/*} 255.255.255.0"
      push "route ${DR_REPL_CIDR%/*} 255.255.255.0"
      keepalive 10 120
      cipher AES-256-GCM
      auth SHA256
      user nobody
      group nogroup
      persist-key
      persist-tun
      status /var/log/openvpn/openvpn-status.log
      verb 3
      explicit-exit-notify 1
      CONF

      mkdir -p /var/log/openvpn

      # MASQUERADE the VPN client pool to the private NIC so packets reaching
      # Classic's fabric have a 10.x source — Classic's routing then forwards
      # via TGW Local back to the egressing IP for replies.
      sysctl --system
      PRIVNIC=\$(ip -o -4 addr show \
        | awk '\$2 !~ /^(lo|tun|tap)/ && \$4 ~ /^10[.]/ {print \$2; exit}' \
        | sed 's/:$//')
      [ -z "\$PRIVNIC" ] && PRIVNIC=eth0
      iptables -t nat -C POSTROUTING -s ${CLASSIC_VPN_CLIENT_POOL} -o "\$PRIVNIC" -j MASQUERADE 2>/dev/null \\
        || iptables -t nat -A POSTROUTING -s ${CLASSIC_VPN_CLIENT_POOL} -o "\$PRIVNIC" -j MASQUERADE
      iptables -C FORWARD -s ${CLASSIC_VPN_CLIENT_POOL} -j ACCEPT 2>/dev/null \\
        || iptables -A FORWARD -s ${CLASSIC_VPN_CLIENT_POOL} -j ACCEPT
      iptables -C FORWARD -d ${CLASSIC_VPN_CLIENT_POOL} -j ACCEPT 2>/dev/null \\
        || iptables -A FORWARD -d ${CLASSIC_VPN_CLIENT_POOL} -j ACCEPT
      netfilter-persistent save

      systemctl enable --now openvpn-server@server

      # Emit a self-contained .ovpn for the laptop.
      PUBIP=\$(curl -s --max-time 10 ifconfig.me || curl -s --max-time 10 https://api.ipify.org)
      cat > "\$OVPN_OUT" <<OVPN
      client
      dev tun
      proto ${CLASSIC_VPN_PROTO}
      remote \$PUBIP ${CLASSIC_VPN_PORT}
      resolv-retry infinite
      nobind
      persist-key
      persist-tun
      remote-cert-tls server
      cipher AES-256-GCM
      auth SHA256
      key-direction 1
      verb 3
      <ca>
      \$(cat pki/ca.crt)
      </ca>
      <cert>
      \$(cat pki/issued/${PROJECT}-client.crt)
      </cert>
      <key>
      \$(cat pki/private/${PROJECT}-client.key)
      </key>
      <tls-auth>
      \$(cat pki/ta.key)
      </tls-auth>
      OVPN
      chmod 600 "\$OVPN_OUT"
      touch /root/.${PROJECT}-ready

runcmd:
  - /usr/local/sbin/${PROJECT}-openvpn-setup.sh
USERDATA
}

ensure_classic_vsi() {
  local ssh_key_id="$1"
  step "Classic VSI: $CLASSIC_VSI_NAME ($CLASSIC_DATACENTER)"
  local id; id=$(get_classic_vsi_id)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "classic vsi exists: $id"
    wait_classic_vsi_active "$id"
    echo "$id"
    return 0
  fi
  log "provisioning classic vsi (~10 min)"
  local ud_file; ud_file=$(mktemp); build_openvpn_userdata > "$ud_file"
  # `sl vs create --output json` actually emits a table format despite the
  # help text claiming JSON support. Look up by hostname after create instead
  # of parsing stdout.
  ibmcloud sl vs create \
    --hostname "$CLASSIC_VSI_NAME" --domain "$CLASSIC_DOMAIN" \
    --datacenter "$CLASSIC_DATACENTER" --flavor "$CLASSIC_VSI_FLAVOR" \
    --os "$CLASSIC_OS" --key "$ssh_key_id" \
    --userfile "$ud_file" --force >/tmp/dr-proto-classic-create.log 2>&1 || true
  rm -f "$ud_file"
  # Allow a few seconds for the VSI to appear in the list
  local tries=0
  while [ $tries -lt 12 ]; do
    id=$(get_classic_vsi_id)
    [ -n "$id" ] && [ "$id" != "null" ] && break
    sleep 5; tries=$((tries+1))
  done
  if [ -z "$id" ] || [ "$id" = "null" ]; then
    warn "classic vsi create — couldn't find $CLASSIC_VSI_NAME after 60s"
    cat /tmp/dr-proto-classic-create.log >&2
    die "classic vsi create failed"
  fi
  ok "provisioning: $id"
  wait_classic_vsi_active "$id"
  echo "$id"
}

wait_classic_vsi_active() {
  local id="$1" tries=0
  while [ $tries -lt 80 ]; do
    local active
    active=$(ibmcloud sl vs detail "$id" --output json 2>/dev/null | jq -r '.activeTransaction // empty')
    if [ -z "$active" ] || [ "$active" = "null" ]; then
      ok "classic vsi $id active"
      return 0
    fi
    sleep 15; tries=$((tries+1))
  done
  die "classic vsi $id did not reach active state in 20 minutes"
}

# Poll for the cloud-init marker file via SSH. The userdata creates
# /root/.${PROJECT}-ready as the very last step after the .ovpn is written.
wait_classic_openvpn_ready() {
  local id="$1" tries=0
  local pubip; pubip=$(get_classic_vsi_public_ip "$id")
  [ -z "$pubip" ] && die "classic vsi $id has no public IP"
  log "waiting for openvpn cloud-init on $pubip (~5–10 min)"
  while [ $tries -lt 60 ]; do
    if ssh -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o ConnectTimeout=5 -o BatchMode=yes "root@$pubip" \
        "test -f /root/.${PROJECT}-ready" 2>/dev/null; then
      ok "openvpn server ready"
      return 0
    fi
    sleep 15; tries=$((tries+1))
  done
  die "openvpn cloud-init did not signal ready in 15 min — check: ssh root@$pubip journalctl -u cloud-final"
}

download_ovpn_config_classic() {
  local id="$1"
  local pubip; pubip=$(get_classic_vsi_public_ip "$id")
  log "scp'ing .ovpn from root@$pubip → $OVPN_PATH"
  scp -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "root@${pubip}:/root/${PROJECT}-client.ovpn" "$OVPN_PATH" >/dev/null
  chmod 600 "$OVPN_PATH"
  ok "ovpn at $OVPN_PATH — import into your OpenVPN client"
}

# Attach a Classic Infrastructure SG to the VSI's public (port=1) NIC that
# only permits OpenVPN + SSH + ICMP from the operator's public IP.
# Operator IP is taken from $OPERATOR_IP (env) or auto-detected via
# ifconfig.me. If neither is available the lockdown is skipped (the VSI is
# left wide open — fine for testing, dangerous in production).
ensure_classic_public_sg() {
  local vsi_id="$1"
  local sg_name="${PROJECT}-vpn-public-sg"

  local op_ip
  if [ -n "${OPERATOR_IP:-}" ]; then
    op_ip="$OPERATOR_IP"
  else
    op_ip=$(curl -s --max-time 5 ifconfig.me 2>/dev/null || \
            curl -s --max-time 5 https://api.ipify.org 2>/dev/null || true)
  fi
  if [ -z "$op_ip" ] || ! echo "$op_ip" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    warn "OPERATOR_IP not set and ifconfig.me lookup failed — skipping public-NIC SG"
    warn "set OPERATOR_IP=<your.public.ip> in .env and re-run build-network to enable"
    return 0
  fi
  step "Classic SG: $sg_name (lock public NIC to $op_ip)"

  local sg_id
  sg_id=$(ibmcloud sl securitygroup list 2>/dev/null | \
    awk -v n="$sg_name" 'NR>1 && $2==n {print $1; exit}')
  if [ -z "$sg_id" ]; then
    log "creating $sg_name"
    sg_id=$(ibmcloud sl securitygroup create -n "$sg_name" \
      -d "dr-proto OpenVPN public NIC — locked to operator IP" \
      --output json 2>/dev/null | jq -r '.id // empty')
    [ -z "$sg_id" ] && die "failed to create classic SG $sg_name"
    ok "created: $sg_id"
    ibmcloud sl securitygroup rule-add "$sg_id" -d ingress -p udp -m "$CLASSIC_VPN_PORT" -M "$CLASSIC_VPN_PORT" -r "$op_ip" >/dev/null && log "  + ingress UDP $CLASSIC_VPN_PORT from $op_ip"
    ibmcloud sl securitygroup rule-add "$sg_id" -d ingress -p tcp -m 22 -M 22 -r "$op_ip" >/dev/null                                       && log "  + ingress TCP 22 from $op_ip"
    ibmcloud sl securitygroup rule-add "$sg_id" -d ingress -p icmp -r "$op_ip" >/dev/null                                                  && log "  + ingress ICMP from $op_ip"
    ibmcloud sl securitygroup rule-add "$sg_id" -d egress -e IPv4 >/dev/null                                                               && log "  + egress all IPv4"
  else
    ok "exists: $sg_id (rule reuse — operator IP changes need rule-edit, see notes)"
  fi

  # Find port=1 (public) NIC on the Classic VSI
  local pub_nic
  pub_nic=$(ibmcloud sl vs detail "$vsi_id" --output json 2>/dev/null | \
    jq -r '.networkComponents[]|select(.port==1)|.id')
  if [ -z "$pub_nic" ]; then
    warn "could not locate public NIC (port=1) for VSI $vsi_id"
    return 0
  fi

  # Attach (idempotent — interface-add is a no-op if already bound)
  if ibmcloud sl securitygroup interface-list "$sg_id" --output json 2>/dev/null | \
       jq -e --arg n "$pub_nic" '.[]|select((.networkComponentId|tostring)==$n)' >/dev/null; then
    ok "SG already attached to public NIC $pub_nic"
  else
    log "attaching SG $sg_id to public NIC $pub_nic"
    ibmcloud sl securitygroup interface-add "$sg_id" -n "$pub_nic" >/dev/null 2>&1 || \
      warn "interface-add failed (may already be attached)"
    ok "attached"
  fi
}

# ============================================================================
# TGW connections (VPC + Classic)
# ============================================================================
ensure_tgw_connection_vpc() {
  local tgw_id="$1" name="$2" vpc_crn="$3"
  local id
  id=$(ibmcloud tg connections "$tgw_id" --output json 2>/dev/null | \
    jq -r --arg n "$name" '.[] | select(.name==$n) | .id' | head -1)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "tgw connection $name exists: $id"
    echo "$id"
    return
  fi
  log "creating tgw vpc connection $name"
  id=$(ibmcloud tg connection-create "$tgw_id" --name "$name" \
    --network-type vpc --network-id "$vpc_crn" --output json | jq -r '.id')
  ok "created: $id"
  wait_tgw_connection_attached "$tgw_id" "$id"
  echo "$id"
}

# network-type=classic is account-scoped; no --network-id needed.
ensure_tgw_classic_connection() {
  local tgw_id="$1" name="$2"
  local id
  id=$(ibmcloud tg connections "$tgw_id" --output json 2>/dev/null | \
    jq -r --arg n "$name" '.[] | select(.name==$n) | .id' | head -1)
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "tgw classic connection $name exists: $id"
    echo "$id"
    return
  fi
  log "creating tgw classic connection $name"
  id=$(ibmcloud tg connection-create "$tgw_id" --name "$name" \
    --network-type classic --output json | jq -r '.id')
  ok "created: $id"
  wait_tgw_connection_attached "$tgw_id" "$id"
  echo "$id"
}

wait_tgw_connection_attached() {
  local tgw_id="$1" conn_id="$2" tries=0
  while [ $tries -lt 60 ]; do
    local s; s=$(ibmcloud tg connection "$tgw_id" "$conn_id" --output json 2>/dev/null | jq -r '.status')
    [ "$s" = "attached" ] && return 0
    sleep 5
    tries=$((tries+1))
  done
  die "tgw connection $conn_id did not attach in 5 minutes"
}

# ============================================================================
# VPC custom routes (advertised /32s for failover scenarios)
# ============================================================================
get_egress_rt_id() {
  local region="$1" vpc_id="$2"
  target_region "$region"
  ibmcloud is vpc "$vpc_id" --output json | jq -r '.default_routing_table.id'
}

# Dedicated routing table that advertises custom routes to TGW.
#
# Background: VPC custom routes only propagate to TGW when their routing
# table has `advertise_routes_to=transit_gateway`. That property requires
# `route_transit_gateway_ingress=true`, which IBM only allows on a routing
# table NOT attached to any subnet. So the default RT (which is attached
# to subnets) can never advertise — we need a dedicated, subnet-less RT.
#
# In v1 this never mattered because only one TGW (Global) was in play and
# advertise=true happened to propagate; in v2's 3-TGW topology the /32
# must reach TGW Local DR specifically, which only happens when the RT
# carrying the route has both ingress + advertise flags set.
get_tgw_advert_rt_id() {
  local region="$1" vpc_id="$2"
  target_region "$region"
  local name="${PROJECT}-tgw-advert-rt"
  ibmcloud is vpc-routing-tables "$vpc_id" --output json 2>/dev/null | \
    jq -r --arg n "$name" '.[]|select(.name==$n)|.id' | head -1
}

ensure_tgw_advert_rt() {
  local region="$1" vpc_id="$2"
  target_region "$region"
  local name="${PROJECT}-tgw-advert-rt"
  local id; id=$(get_tgw_advert_rt_id "$region" "$vpc_id")
  if [ -n "$id" ] && [ "$id" != "null" ]; then
    ok "tgw advert RT exists: $id"
  else
    log "creating tgw advert RT $name"
    id=$(ibmcloud is vpc-routing-table-create "$vpc_id" \
      --name "$name" \
      --transit-gateway-ingress true \
      --advertise-routes-to transit_gateway \
      --output json | jq -r '.id')
    ok "created: $id"
  fi
  echo "$id"
}

ensure_advertised_route() {
  local region="$1" vpc_id="$2" rt_id="$3" name="$4" dest="$5" zone="$6" next_hop="$7" advertise="$8"
  target_region "$region"
  local existing_id
  existing_id=$(ibmcloud is vpc-routing-table-routes "$vpc_id" "$rt_id" --output json 2>/dev/null | \
    jq -r --arg n "$name" '.[] | select(.name==$n) | .id' | head -1)
  if [ -z "$existing_id" ] || [ "$existing_id" = "null" ]; then
    log "creating route $name → $dest (advertise=$advertise)"
    ibmcloud is vpc-routing-table-route-create "$vpc_id" "$rt_id" \
      --zone "$zone" --destination "$dest" --action deliver \
      --next-hop "$next_hop" --advertise "$advertise" --name "$name" \
      --output json >/dev/null
  else
    local cur; cur=$(ibmcloud is vpc-routing-table-route "$vpc_id" "$rt_id" "$existing_id" --output json | jq -r '.advertise')
    if [ "$cur" != "$advertise" ]; then
      log "updating route $name advertise: $cur → $advertise"
      ibmcloud is vpc-routing-table-route-update "$vpc_id" "$rt_id" "$existing_id" \
        --advertise "$advertise" --output json >/dev/null
    fi
  fi
}

set_advertise() {
  local region="$1" vpc_id="$2" rt_id="$3" name="$4" advertise="$5"
  target_region "$region"
  local rid
  rid=$(ibmcloud is vpc-routing-table-routes "$vpc_id" "$rt_id" --output json 2>/dev/null | \
    jq -r --arg n "$name" '.[] | select(.name==$n) | .id' | head -1)
  [ -z "$rid" ] && return 0
  local cur; cur=$(ibmcloud is vpc-routing-table-route "$vpc_id" "$rt_id" "$rid" --output json | jq -r '.advertise')
  [ "$cur" = "$advertise" ] && return 0
  log "advertise: $name $cur → $advertise"
  ibmcloud is vpc-routing-table-route-update "$vpc_id" "$rt_id" "$rid" \
    --advertise "$advertise" --output json >/dev/null
}

# ============================================================================
# TGW prefix filters (permanent deny on Global; per scenario on the Local VPC connections)
# ============================================================================
clear_filters() {
  local tgw_id="$1" conn_id="$2"
  local fids; fids=$(ibmcloud tg prefix-filters "$tgw_id" "$conn_id" --output json 2>/dev/null | jq -r '.[].id')
  for f in $fids; do
    ibmcloud tg prefix-filter-delete "$tgw_id" "$conn_id" "$f" --force >/dev/null 2>&1 || true
  done
}

add_filter() {
  local tgw_id="$1" conn_id="$2" action="$3" prefix="$4" ge="$5" le="$6" before="${7:-}"
  local args=("$tgw_id" "$conn_id" --action "$action" --prefix "$prefix" --ge "$ge" --le "$le")
  [ -n "$before" ] && args+=(--before "$before")
  ibmcloud tg prefix-filter-create "${args[@]}" --output json | jq -r '.id'
}

# TGW Global only carries replication-plane traffic (prod-repl ↔ dr-repl).
# The prod-plane CIDR (10.50.10.0/24) is the laptop's path via TGW Local +
# Classic, never cross-region. We apply a permanent deny on TGW Global's
# vpc-prod and vpc-dr connections (any prefix length 24–32 inside PROD_CIDR)
# at build time so apply_scenario never has to touch Global.
ensure_tgw_global_lockdown() {
  local tgw_global="$1" conn_prod_g="$2" conn_dr_g="$3"
  step "TGW Global lockdown: deny prod-plane on conn-prod + conn-dr"
  for conn_name_pair in "conn-prod-g:$conn_prod_g" "conn-dr-g:$conn_dr_g"; do
    local label=${conn_name_pair%%:*} cid=${conn_name_pair##*:}
    local existing
    existing=$(ibmcloud tg prefix-filters "$tgw_global" "$cid" --output json 2>/dev/null | \
      jq -r --arg p "$PROD_CIDR" '.[]|select(.action=="deny" and .prefix==$p and .ge==24 and .le==32)|.id' | head -1)
    if [ -n "$existing" ]; then
      ok "$label: prod-plane deny already in place"
    else
      add_filter "$tgw_global" "$cid" deny "$PROD_CIDR" 24 32 >/dev/null
      ok "$label: added deny $PROD_CIDR ge=24 le=32"
    fi
  done
}

# Scenarios:
#   1 = prod /24 only (DR silent)
#   2 = prod /24 + DR /32 for .15 (LPM steals .15)
#   3 = DR /24 only (prod silent)
#
# TGW Global has a permanent deny on PROD_CIDR (24–32) applied at build time
# by ensure_tgw_global_lockdown — Global only carries repl-plane traffic.
# apply_scenario therefore only touches the TGW Local connections, which is
# what the laptop's path (Classic-attachment) actually traverses.
apply_scenario() {
  local n="$1"
  local tgw_local_prod; tgw_local_prod=$(get_tgw_id_by_name "$TGW_LOCAL_PROD_NAME")
  local tgw_local_dr;   tgw_local_dr=$(get_tgw_id_by_name "$TGW_LOCAL_DR_NAME")
  [ -z "$tgw_local_prod" ] && die "TGW Local prod not built — run build-network first"
  [ -z "$tgw_local_dr" ]   && die "TGW Local dr not built — run build-network first"

  local conn_prod_l conn_dr_l
  conn_prod_l=$(ibmcloud tg connections "$tgw_local_prod" --output json | jq -r --arg n "$CONN_VPC_PROD_LOCAL" '.[]|select(.name==$n)|.id')
  conn_dr_l=$(ibmcloud   tg connections "$tgw_local_dr"   --output json | jq -r --arg n "$CONN_VPC_DR_LOCAL"   '.[]|select(.name==$n)|.id')
  [ -z "$conn_prod_l" ] && die "prod conn on $TGW_LOCAL_PROD_NAME missing"
  [ -z "$conn_dr_l" ]   && die "dr conn on $TGW_LOCAL_DR_NAME missing"

  local vpc_prod_id vpc_dr_id rt_prod rt_dr
  vpc_prod_id=$(get_vpc_id "$REGION_PROD" "$VPC_PROD")
  vpc_dr_id=$(get_vpc_id "$REGION_DR" "$VPC_DR")
  rt_prod=$(get_tgw_advert_rt_id "$REGION_PROD" "$vpc_prod_id")
  rt_dr=$(get_tgw_advert_rt_id "$REGION_DR" "$vpc_dr_id")
  [ -z "$rt_prod" ] && die "TGW advert RT missing in vpc-prod — run build-dr first"
  [ -z "$rt_dr" ]   && die "TGW advert RT missing in vpc-dr — run build-dr first"

  step "Applying scenario $n"
  log "clearing existing prefix filters on Local-prod + Local-dr conns"
  clear_filters "$tgw_local_prod" "$conn_prod_l"
  clear_filters "$tgw_local_dr"   "$conn_dr_l"

  set_advertise "$REGION_PROD" "$vpc_prod_id" "$rt_prod" "${PROJECT}-route-15" false
  set_advertise "$REGION_PROD" "$vpc_prod_id" "$rt_prod" "${PROJECT}-route-20" false
  set_advertise "$REGION_DR"   "$vpc_dr_id"   "$rt_dr"   "${PROJECT}-route-15" false
  set_advertise "$REGION_DR"   "$vpc_dr_id"   "$rt_dr"   "${PROJECT}-route-20" false

  case "$n" in
    1)
      log "scenario 1: prod /24 wins (deny /24 on Local-dr)"
      add_filter "$tgw_local_dr" "$conn_dr_l" deny "$PROD_CIDR" 24 24 >/dev/null
      ;;
    2)
      log "scenario 2: prod /24 + dr /32 (LPM steal of .15 on Local-dr)"
      local l_deny; l_deny=$(add_filter "$tgw_local_dr" "$conn_dr_l" deny "$PROD_CIDR" 24 24)
      add_filter "$tgw_local_dr" "$conn_dr_l" permit "$PROD_CIDR" 32 32 "$l_deny" >/dev/null
      set_advertise "$REGION_DR" "$vpc_dr_id" "$rt_dr" "${PROJECT}-route-15" true
      ;;
    3)
      log "scenario 3: dr /24 wins (deny /24 on Local-prod)"
      add_filter "$tgw_local_prod" "$conn_prod_l" deny "$PROD_CIDR" 24 24 >/dev/null
      ;;
    *) die "Unknown scenario: $n (use 1, 2, or 3)" ;;
  esac
  ok "scenario $n applied"
}

# ============================================================================
# Teardown helpers
# ============================================================================
delete_instance_if_exists() {
  local region="$1" name="$2"
  target_region "$region"
  local id; id=$(ibmcloud is instance "$name" --output json 2>/dev/null | jq -r '.id' || true)
  [ -z "$id" ] || [ "$id" = "null" ] && return 0
  log "deleting vsi $name"
  ibmcloud is instance-delete "$id" --force >/dev/null
  local tries=0
  while [ $tries -lt 60 ]; do
    ibmcloud is instance "$id" >/dev/null 2>&1 || return 0
    sleep 5; tries=$((tries+1))
  done
  warn "vsi $name still present after teardown wait"
}

delete_subnet_if_exists() {
  local region="$1" name="$2"
  target_region "$region"
  local id; id=$(ibmcloud is subnet "$name" --output json 2>/dev/null | jq -r '.id')
  [ -z "$id" ] || [ "$id" = "null" ] && return 0
  log "deleting subnet $name"
  ibmcloud is subnet-delete "$id" --force >/dev/null 2>&1 || warn "subnet delete failed"
  local tries=0
  while [ $tries -lt 30 ]; do
    ibmcloud is subnet "$id" >/dev/null 2>&1 || return 0
    sleep 5; tries=$((tries+1))
  done
}

delete_sg_if_exists() {
  local region="$1" vpc_id="$2" name="$3"
  target_region "$region"
  local id; id=$(ibmcloud is security-group "$name" --vpc "$vpc_id" --output json 2>/dev/null | jq -r '.id')
  [ -z "$id" ] || [ "$id" = "null" ] && return 0
  log "deleting sg $name"
  ibmcloud is security-group-delete "$id" --force >/dev/null 2>&1 || warn "sg delete failed (may have references)"
}

delete_routes_in_vpc() {
  local region="$1" vpc_id="$2"
  target_region "$region"
  local rt; rt=$(ibmcloud is vpc "$vpc_id" --output json | jq -r '.default_routing_table.id')
  for rid in $(ibmcloud is vpc-routing-table-routes "$vpc_id" "$rt" --output json 2>/dev/null | \
                jq -r --arg p "$PROJECT" '.[]|select(.name|startswith($p))|.id'); do
    log "deleting route $rid"
    ibmcloud is vpc-routing-table-route-delete "$vpc_id" "$rt" "$rid" --force >/dev/null 2>&1 || true
  done
}

delete_vpc_if_exists() {
  local region="$1" name="$2"
  local id; id=$(get_vpc_id "$region" "$name" || true)
  [ -z "$id" ] || [ "$id" = "null" ] && { ok "vpc $name already absent"; return 0; }
  target_region "$region"
  log "deleting vpc $name"
  ibmcloud is vpc-delete "$id" --force >/dev/null 2>&1 || \
    warn "vpc $name delete failed (retry after subnet/SG cleanup settles)"
}

delete_classic_vsi_if_exists() {
  local id; id=$(get_classic_vsi_id)
  [ -z "$id" ] || [ "$id" = "null" ] && { ok "classic vsi already absent"; return 0; }
  log "cancelling classic vsi $CLASSIC_VSI_NAME ($id)"
  ibmcloud sl vs cancel "$id" -f >/dev/null 2>&1 || \
    warn "classic cancel failed (manual: ibmcloud sl vs cancel $id -f)"
}

delete_classic_public_sg_if_exists() {
  local sg_name="${PROJECT}-vpn-public-sg"
  local sg_id
  sg_id=$(ibmcloud sl securitygroup list 2>/dev/null | \
    awk -v n="$sg_name" 'NR>1 && $2==n {print $1; exit}')
  [ -z "$sg_id" ] && { ok "classic SG $sg_name already absent"; return 0; }
  log "removing classic SG $sg_name ($sg_id) — detach interfaces first"
  for nic in $(ibmcloud sl securitygroup interface-list "$sg_id" --output json 2>/dev/null | \
                jq -r '.[]|.networkComponentId'); do
    ibmcloud sl securitygroup interface-remove "$sg_id" -n "$nic" >/dev/null 2>&1 || true
  done
  ibmcloud sl securitygroup delete "$sg_id" -f >/dev/null 2>&1 || warn "classic SG delete failed"
}

delete_tgw_connections_if_exists() {
  local tgw_id="$1"
  [ -z "$tgw_id" ] && return 0
  local cn
  for cn in $(ibmcloud tg connections "$tgw_id" --output json | jq -r --arg p "$PROJECT" '.[]|select(.name|startswith($p))|.id'); do
    log "deleting tgw connection $cn"
    ibmcloud tg connection-delete "$tgw_id" "$cn" --force >/dev/null 2>&1 || true
  done
  # Connection detach can take 30–60s; gateway-delete fails if any remain.
  local waited=0
  while [ "$waited" -lt 24 ]; do
    local remaining; remaining=$(ibmcloud tg connections "$tgw_id" --output json 2>/dev/null | jq -r '.|length')
    [ "${remaining:-0}" = "0" ] && return 0
    sleep 5; waited=$((waited+1))
  done
  warn "tgw $tgw_id still has connections after 2 min"
}

delete_tgw_if_exists() {
  local name="$1"
  local id; id=$(get_tgw_id_by_name "$name")
  [ -z "$id" ] && { ok "tgw $name already absent"; return 0; }
  delete_tgw_connections_if_exists "$id"
  log "deleting tgw $name"
  ibmcloud tg gateway-delete "$id" --force >/dev/null 2>&1 || warn "tgw $name delete failed (try again later)"
}

# ============================================================================
# T1 — Network foundation
# ============================================================================
preflight_t1() {
  echo
  echo "=== ${PROJECT} v2 preflight ==="
  cat <<EOF
  REGION_PROD             = $REGION_PROD   (zone: $ZONE_PROD)
  REGION_DR               = $REGION_DR     (zone: $ZONE_DR)
  TGW_LOCATION (Global)   = $TGW_LOCATION
  CLASSIC_DATACENTER      = $CLASSIC_DATACENTER
  CLASSIC_VSI_FLAVOR      = $CLASSIC_VSI_FLAVOR
  CLASSIC_VPN_CLIENT_POOL = $CLASSIC_VPN_CLIENT_POOL
  RG_NAME                 = $RG_NAME
EOF
  echo
  echo "Press Ctrl-C in the next 5s to abort."
  sleep 5
}

cmd_build_network() {
  require_cli
  preflight_t1
  local rg_id; rg_id=$(ensure_rg)

  # SSH keys (VPC + Classic)
  ensure_ssh_key_local
  ensure_ssh_key_region "$REGION_PROD" "$rg_id"
  ensure_ssh_key_region "$REGION_DR"   "$rg_id"
  local key_prod_id; key_prod_id=$(get_ssh_key_id "$REGION_PROD")
  local key_dr_id;   key_dr_id=$(get_ssh_key_id   "$REGION_DR")
  local classic_key_id; classic_key_id=$(ensure_classic_ssh_key)

  # VPCs + repl subnets only (prod-plane subnets created in cmd_build_dr)
  step "Prod VPC ($VPC_PROD) in $REGION_PROD"
  local vpc_prod; vpc_prod=$(ensure_vpc "$REGION_PROD" "$VPC_PROD" "$rg_id")
  ensure_address_prefix "$REGION_PROD" "$vpc_prod" "$ZONE_PROD" "$PROD_REPL_CIDR"
  local sub_prod_repl; sub_prod_repl=$(ensure_subnet "$REGION_PROD" "$vpc_prod" "$SUBNET_PROD_REPL" "$ZONE_PROD" "$PROD_REPL_CIDR" "$rg_id")

  step "DR VPC ($VPC_DR) in $REGION_DR"
  local vpc_dr; vpc_dr=$(ensure_vpc "$REGION_DR" "$VPC_DR" "$rg_id")
  ensure_address_prefix "$REGION_DR" "$vpc_dr" "$ZONE_DR" "$DR_REPL_CIDR"
  local sub_dr_repl; sub_dr_repl=$(ensure_subnet "$REGION_DR" "$vpc_dr" "$SUBNET_DR_REPL" "$ZONE_DR" "$DR_REPL_CIDR" "$rg_id")

  # Mgmt-plane SGs — VPN client traffic arrives post-MASQUERADE with source =
  # Classic VSI's backend CIDR (in 10.x). Cross-region prod↔dr also allowed.
  step "Security groups for repl plane"
  local sg_prod_repl_id; sg_prod_repl_id=$(ensure_sg "$REGION_PROD" "$vpc_prod" "$SG_PROD_REPL" "$rg_id")
  local sg_dr_repl_id;   sg_dr_repl_id=$(ensure_sg   "$REGION_DR"   "$vpc_dr"   "$SG_DR_REPL"   "$rg_id")
  for r_sg in "$REGION_PROD:$sg_prod_repl_id" "$REGION_DR:$sg_dr_repl_id"; do
    local r="${r_sg%%:*}" sg="${r_sg##*:}"
    add_sg_rule "$r" "$sg" tcp  "$CLASSIC_PRIVATE_CIDR" 22 22
    add_sg_rule "$r" "$sg" icmp "$CLASSIC_PRIVATE_CIDR"
  done
  add_sg_rule "$REGION_PROD" "$sg_prod_repl_id" tcp  "$DR_REPL_CIDR"   22 22
  add_sg_rule "$REGION_PROD" "$sg_prod_repl_id" icmp "$DR_REPL_CIDR"
  add_sg_rule "$REGION_DR"   "$sg_dr_repl_id"   tcp  "$PROD_REPL_CIDR" 22 22
  add_sg_rule "$REGION_DR"   "$sg_dr_repl_id"   icmp "$PROD_REPL_CIDR"
  add_sg_outbound_default "$REGION_PROD" "$sg_prod_repl_id"
  add_sg_outbound_default "$REGION_DR"   "$sg_dr_repl_id"

  # TGWs — Global + 2 Locals
  local tgw_global_id;     tgw_global_id=$(ensure_tgw_global "$rg_id")
  local tgw_local_prod_id; tgw_local_prod_id=$(ensure_tgw_local "$TGW_LOCAL_PROD_NAME" "$REGION_PROD" "$rg_id")
  local tgw_local_dr_id;   tgw_local_dr_id=$(ensure_tgw_local   "$TGW_LOCAL_DR_NAME"   "$REGION_DR"   "$rg_id")

  # Classic VSI (slow — ~10 min provision + cloud-init)
  local classic_id; classic_id=$(ensure_classic_vsi "$classic_key_id")

  # TGW connections — VPC attachments to Global + Local; Classic on both Locals
  step "TGW connections (VPC + Classic)"
  local vpc_prod_crn vpc_dr_crn
  target_region "$REGION_PROD"
  vpc_prod_crn=$(ibmcloud is vpc "$vpc_prod" --output json | jq -r '.crn')
  target_region "$REGION_DR"
  vpc_dr_crn=$(ibmcloud is vpc "$vpc_dr" --output json | jq -r '.crn')

  ensure_tgw_connection_vpc     "$tgw_global_id"     "$CONN_VPC_PROD_GLOBAL"    "$vpc_prod_crn" >/dev/null
  ensure_tgw_connection_vpc     "$tgw_global_id"     "$CONN_VPC_DR_GLOBAL"      "$vpc_dr_crn"   >/dev/null
  ensure_tgw_connection_vpc     "$tgw_local_prod_id" "$CONN_VPC_PROD_LOCAL"     "$vpc_prod_crn" >/dev/null
  ensure_tgw_connection_vpc     "$tgw_local_dr_id"   "$CONN_VPC_DR_LOCAL"       "$vpc_dr_crn"   >/dev/null
  ensure_tgw_classic_connection "$tgw_local_prod_id" "$CONN_CLASSIC_LOCAL_PROD" >/dev/null
  ensure_tgw_classic_connection "$tgw_local_dr_id"   "$CONN_CLASSIC_LOCAL_DR"   >/dev/null

  # TGW Global only carries repl-plane traffic — permanently deny prod-plane CIDR on both Global VPC conns.
  local conn_prod_g_id conn_dr_g_id
  conn_prod_g_id=$(ibmcloud tg connections "$tgw_global_id" --output json | jq -r --arg n "$CONN_VPC_PROD_GLOBAL" '.[]|select(.name==$n)|.id')
  conn_dr_g_id=$(ibmcloud   tg connections "$tgw_global_id" --output json | jq -r --arg n "$CONN_VPC_DR_GLOBAL"   '.[]|select(.name==$n)|.id')
  ensure_tgw_global_lockdown "$tgw_global_id" "$conn_prod_g_id" "$conn_dr_g_id"

  # Lock public NIC with a Classic SG before exposing services
  ensure_classic_public_sg "$classic_id"

  # Wait for OpenVPN cloud-init, then SCP the .ovpn
  wait_classic_openvpn_ready "$classic_id"
  download_ovpn_config_classic "$classic_id"

  # Mgmt-plane test VSIs
  step "T1 repl VSIs"
  ensure_vsi "$REGION_PROD" "$vpc_prod" "$VSI_PROD_REPL_15" "$ZONE_PROD" \
    "$sub_prod_repl" "$sg_prod_repl_id" "$T1_VSI_REPL_PROD_IP" "$key_prod_id" "$rg_id" "vsi-prod-repl-15" >/dev/null
  ensure_vsi "$REGION_DR"   "$vpc_dr"   "$VSI_DR_REPL_15"   "$ZONE_DR" \
    "$sub_dr_repl"   "$sg_dr_repl_id"   "$T1_VSI_REPL_DR_IP"   "$key_dr_id"   "$rg_id" "vsi-dr-repl-15" >/dev/null

  step "T1 build complete"
  echo
  log "Next: import $OVPN_PATH into your OpenVPN client, then run ./dr-proto.sh test-network"
}

cmd_test_network() {
  require_cli
  step "T1 validation — ping repl VSIs from this host (laptop must be on the .ovpn VPN)"
  for ip in "$T1_VSI_REPL_PROD_IP" "$T1_VSI_REPL_DR_IP"; do
    if ping -c 2 -W 3 "$ip" >/dev/null 2>&1; then
      ok "ping $ip → reachable"
    else
      warn "ping $ip → unreachable (are you connected via $OVPN_PATH?)"
    fi
  done
  step "Cross-region repl: prod-repl → dr-repl via TGW Global"
  if ssh -i "$KEY_PATH" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
       -o ConnectTimeout=5 -o BatchMode=yes "${DEFAULT_SSH_USER}@${T1_VSI_REPL_PROD_IP}" \
       "ping -c 2 -W 3 ${T1_VSI_REPL_DR_IP}" >/dev/null 2>&1; then
    ok "prod-repl → dr-repl OK (TGW Global)"
  else
    warn "cross-region ping failed (check ssh + SG rules)"
  fi
}

# ============================================================================
# T2 — DR overlay
# ============================================================================
cmd_build_dr() {
  require_cli

  local vpc_prod; vpc_prod=$(get_vpc_id "$REGION_PROD" "$VPC_PROD")
  local vpc_dr;   vpc_dr=$(get_vpc_id   "$REGION_DR"   "$VPC_DR")
  local tgw_global_id; tgw_global_id=$(get_tgw_id_by_name "$TGW_GLOBAL_NAME")
  [ -z "$vpc_prod" ] || [ "$vpc_prod" = "null" ] && die "vpc-prod not found — run build-network first"
  [ -z "$vpc_dr" ]   || [ "$vpc_dr"   = "null" ] && die "vpc-dr not found — run build-network first"
  [ -z "$tgw_global_id" ] && die "TGW Global not found — run build-network first"

  step "T2 — DR overlay onto T1"
  local rg_id;       rg_id=$(get_rg_id)
  local key_prod_id; key_prod_id=$(get_ssh_key_id "$REGION_PROD")
  local key_dr_id;   key_dr_id=$(get_ssh_key_id   "$REGION_DR")

  # Prod-plane address prefixes + subnets (colliding /24 — the demo's point)
  step "Prod-plane subnets ($PROD_CIDR in both VPCs)"
  ensure_address_prefix "$REGION_PROD" "$vpc_prod" "$ZONE_PROD" "$PROD_CIDR"
  ensure_address_prefix "$REGION_DR"   "$vpc_dr"   "$ZONE_DR"   "$PROD_CIDR"
  local sub_prod; sub_prod=$(ensure_subnet "$REGION_PROD" "$vpc_prod" "$SUBNET_PROD" "$ZONE_PROD" "$PROD_CIDR" "$rg_id")
  local sub_dr;   sub_dr=$(ensure_subnet   "$REGION_DR"   "$vpc_dr"   "$SUBNET_DR"   "$ZONE_DR"   "$PROD_CIDR" "$rg_id")

  # Prod-plane SGs — allow VPN client traffic (post-MASQUERADE = Classic private CIDR)
  step "Prod-plane SGs"
  local sg_prod_id; sg_prod_id=$(ensure_sg "$REGION_PROD" "$vpc_prod" "$SG_PROD" "$rg_id")
  local sg_dr_id;   sg_dr_id=$(ensure_sg   "$REGION_DR"   "$vpc_dr"   "$SG_DR"   "$rg_id")
  for r_sg in "$REGION_PROD:$sg_prod_id" "$REGION_DR:$sg_dr_id"; do
    local r="${r_sg%%:*}" sg="${r_sg##*:}"
    add_sg_rule "$r" "$sg" tcp  "$CLASSIC_PRIVATE_CIDR" 80 80
    add_sg_rule "$r" "$sg" tcp  "$CLASSIC_PRIVATE_CIDR" 22 22
    add_sg_rule "$r" "$sg" icmp "$CLASSIC_PRIVATE_CIDR"
    add_sg_outbound_default "$r" "$sg"
  done

  # T1 repl subnet IDs (for RMM VSI placement + dual-NIC mgmt plane on test VSIs)
  target_region "$REGION_DR"
  local sub_dr_repl_id; sub_dr_repl_id=$(ibmcloud is subnet "$SUBNET_DR_REPL" --output json | jq -r '.id')
  local sg_dr_repl_id;  sg_dr_repl_id=$(ibmcloud is security-group "$SG_DR_REPL" --vpc "$vpc_dr" --output json | jq -r '.id')
  target_region "$REGION_PROD"
  local sub_prod_repl_id; sub_prod_repl_id=$(ibmcloud is subnet "$SUBNET_PROD_REPL" --output json | jq -r '.id')
  local sg_prod_repl_id;  sg_prod_repl_id=$(ibmcloud is security-group "$SG_PROD_REPL" --vpc "$vpc_prod" --output json | jq -r '.id')

  # Test VSIs (dual-NIC: prod-plane primary + mgmt-plane secondary)
  step "Test VSIs (dual-NIC: prod-plane + mgmt-plane)"
  ensure_vsi "$REGION_PROD" "$vpc_prod" "$VSI_PROD_15" "$ZONE_PROD" \
    "$sub_prod" "$sg_prod_id" "$VSI_15_IP" "$key_prod_id" "$rg_id" "vsi-prod-15" "on" \
    "$sub_prod_repl_id" "$sg_prod_repl_id" "$VSI_PROD_15_MGMT_IP" "$DR_REPL_CIDR" >/dev/null
  ensure_churn_volume "$REGION_PROD" "$VSI_PROD_15" "$rg_id"
  ensure_vsi "$REGION_PROD" "$vpc_prod" "$VSI_PROD_20" "$ZONE_PROD" \
    "$sub_prod" "$sg_prod_id" "$VSI_20_IP" "$key_prod_id" "$rg_id" "vsi-prod-20" "on" \
    "$sub_prod_repl_id" "$sg_prod_repl_id" "$VSI_PROD_20_MGMT_IP" "$DR_REPL_CIDR" >/dev/null
  ensure_churn_volume "$REGION_PROD" "$VSI_PROD_20" "$rg_id"
  ensure_vsi "$REGION_DR"   "$vpc_dr"   "$VSI_DR_15"   "$ZONE_DR" \
    "$sub_dr"   "$sg_dr_id"   "$VSI_15_IP" "$key_dr_id"   "$rg_id" "vsi-dr-15" "off" \
    "$sub_dr_repl_id" "$sg_dr_repl_id" "$VSI_DR_15_MGMT_IP" "$PROD_REPL_CIDR" >/dev/null
  ensure_vsi "$REGION_DR"   "$vpc_dr"   "$VSI_DR_20"   "$ZONE_DR" \
    "$sub_dr"   "$sg_dr_id"   "$VSI_20_IP" "$key_dr_id"   "$rg_id" "vsi-dr-20" "off" \
    "$sub_dr_repl_id" "$sg_dr_repl_id" "$VSI_DR_20_MGMT_IP" "$PROD_REPL_CIDR" >/dev/null

  step "RMM and PGW"
  case "$RMM_MODE" in
    pretend)
      ensure_vsi "$REGION_DR" "$vpc_dr" "$VSI_RMM" "$ZONE_DR" \
        "$sub_dr_repl_id" "$sg_dr_repl_id" "$RMM_REPL_DR" "$key_dr_id" "$rg_id" "pretend-rmm" >/dev/null
      ;;
    catalog)
      ensure_rmm_catalog_vsi "$REGION_DR" "$vpc_dr" "$VSI_RMM" "$ZONE_DR" \
        "$sub_dr_repl_id" "$sg_dr_repl_id" "$RMM_REPL_DR" "$key_dr_id" "$rg_id"
      ;;
    none) log "RMM_MODE=none — skipping RMM VSI" ;;
    *)    die "Unknown RMM_MODE: $RMM_MODE" ;;
  esac
  local pgw_id; pgw_id=$(ensure_pgw "$REGION_DR" "$vpc_dr" "${PROJECT}-dr-repl-pgw" "$ZONE_DR" "$rg_id")
  attach_pgw_to_subnet "$REGION_DR" "$sub_dr_repl_id" "$pgw_id"

  # Pre-stage /32 advertised routes on a dedicated TGW-advertisement RT.
  # See get_tgw_advert_rt_id for why a separate RT is required (IBM forbids
  # ingress flags on subnet-attached default RTs).
  step "Pre-stage /32 routes on TGW advert RT (advertise=false)"
  local rt_prod rt_dr
  rt_prod=$(ensure_tgw_advert_rt "$REGION_PROD" "$vpc_prod")
  rt_dr=$(ensure_tgw_advert_rt   "$REGION_DR"   "$vpc_dr")
  ensure_advertised_route "$REGION_PROD" "$vpc_prod" "$rt_prod" "${PROJECT}-route-15" \
    "${VSI_15_IP}/32" "$ZONE_PROD" "$VSI_15_IP" false
  ensure_advertised_route "$REGION_PROD" "$vpc_prod" "$rt_prod" "${PROJECT}-route-20" \
    "${VSI_20_IP}/32" "$ZONE_PROD" "$VSI_20_IP" false
  ensure_advertised_route "$REGION_DR"   "$vpc_dr"   "$rt_dr"   "${PROJECT}-route-15" \
    "${VSI_15_IP}/32" "$ZONE_DR"   "$VSI_15_IP" false
  ensure_advertised_route "$REGION_DR"   "$vpc_dr"   "$rt_dr"   "${PROJECT}-route-20" \
    "${VSI_20_IP}/32" "$ZONE_DR"   "$VSI_20_IP" false

  step "T2 build complete"
  echo
  log "Next: ./dr-proto.sh scenario 1 && ./dr-proto.sh test"
}

# ============================================================================
# Test / status / failover / demo
# ============================================================================
curl_via_vpn() {
  local ip="$1"
  curl -s --max-time 5 --connect-timeout 3 "http://${ip}/" 2>/dev/null | tr -d '[:space:]'
}

route_report_fetch() {
  local tgw_id="$1" tries=0 rid status
  rid=$(ibmcloud tg route-report-create "$tgw_id" --output json 2>/dev/null | jq -r '.id')
  while [ $tries -lt 30 ]; do
    status=$(ibmcloud tg route-report "$tgw_id" "$rid" --output json 2>/dev/null | jq -r '.status')
    [ "$status" = "complete" ] && { echo "$rid"; return 0; }
    sleep 3
    tries=$((tries+1))
  done
  return 1
}

cmd_test() {
  require_cli
  local tgw_id; tgw_id=$(get_tgw_id_by_name "$TGW_GLOBAL_NAME")
  [ -z "$tgw_id" ] && die "TGW Global missing"
  step "Functional test (curl from this host via VPN)"
  local body
  body=$(curl_via_vpn "$VSI_15_IP")
  echo "  curl http://$VSI_15_IP/ → '${body}'"
  body=$(curl_via_vpn "$VSI_20_IP")
  echo "  curl http://$VSI_20_IP/ → '${body}'"

  step "Control-plane: TGW Global route report"
  log "fetching route report (~30s)..."
  local rid
  rid=$(route_report_fetch "$tgw_id") || die "route report did not complete in time"
  ibmcloud tg route-report "$tgw_id" "$rid" --output json | \
    jq -r --arg p "$PROJECT" '.connections[]? | select(.name|startswith($p)) | "  [\(.name)] " as $h | (.routes[]? | "\($h)\(.prefix)")'
}

cmd_status() {
  require_cli
  echo
  echo "=== ${PROJECT} status (v2) ==="
  for n in "$TGW_GLOBAL_NAME" "$TGW_LOCAL_PROD_NAME" "$TGW_LOCAL_DR_NAME"; do
    local id; id=$(get_tgw_id_by_name "$n")
    echo "TGW $n: ${id:-(none)}"
    if [ -n "$id" ]; then
      ibmcloud tg connections "$id" --output json 2>/dev/null | \
        jq -r '.[] | "  \(.name) [\(.status)] type=\(.network_type)"'
    fi
  done
  echo
  echo "Classic VSI:"
  local cid; cid=$(get_classic_vsi_id)
  if [ -n "$cid" ]; then
    local pubip privip
    pubip=$(get_classic_vsi_public_ip "$cid")
    privip=$(get_classic_vsi_private_ip "$cid")
    echo "  $CLASSIC_VSI_NAME id=$cid public=$pubip private=$privip"
  else
    echo "  (none)"
  fi
  echo
  echo "VPCs:"
  for r in "$REGION_PROD" "$REGION_DR"; do
    target_region "$r"
    ibmcloud is vpcs --all-resource-groups --output json 2>/dev/null | \
      jq -r --arg p "$PROJECT" '.[] | select(.name|startswith($p)) | "  ['"$r"'] \(.name) status=\(.status)"' || true
  done
  echo
  echo "VSIs:"
  for r in "$REGION_PROD" "$REGION_DR"; do
    target_region "$r"
    ibmcloud is instances --all-resource-groups --output json 2>/dev/null | \
      jq -r --arg p "$PROJECT" '.[] | select(.name|startswith($p)) |
        (.network_attachments // []
          | map(.primary_ip.address)
          | unique
          | join(", ")) as $att_ips |
        (if ($att_ips | length) > 0
           then $att_ips
           else (.primary_network_attachment.primary_ip.address // .primary_network_interface.primary_ipv4_address // "?")
         end) as $ips |
        "  ['"$r"'] \(.name) [\(.status)] ips=\($ips)"' || true
  done
  echo
  echo "Active scenario filters (on the local gateways' VPC connections):"
  for pair in "$TGW_LOCAL_PROD_NAME:$CONN_VPC_PROD_LOCAL" "$TGW_LOCAL_DR_NAME:$CONN_VPC_DR_LOCAL"; do
    local tgw_id; tgw_id=$(get_tgw_id_by_name "${pair%%:*}")
    [ -z "$tgw_id" ] && continue
    local cn="${pair##*:}" cid
    cid=$(ibmcloud tg connections "$tgw_id" --output json | jq -r --arg n "$cn" '.[]|select(.name==$n)|.id')
    [ -z "$cid" ] && continue
    local f
    f=$(ibmcloud tg prefix-filters "$tgw_id" "$cid" --output json 2>/dev/null | \
      jq -r '.[] | "    \(.action) \(.prefix) ge=\(.ge // "-") le=\(.le // "-")"')
    echo "  $cn:"
    [ -n "$f" ] && echo "$f" || echo "    (no filters)"
  done
  echo
  echo "/32 advertised state (on TGW advert RT):"
  for pair in "$REGION_PROD:$VPC_PROD" "$REGION_DR:$VPC_DR"; do
    local r="${pair%%:*}" v="${pair##*:}"
    target_region "$r"
    local vid; vid=$(ibmcloud is vpc "$v" --output json 2>/dev/null | jq -r '.id')
    [ -z "$vid" ] || [ "$vid" = "null" ] && continue
    local rt; rt=$(get_tgw_advert_rt_id "$r" "$vid")
    [ -z "$rt" ] && { echo "  [$r / $v] (no tgw advert RT yet — run build-dr)"; continue; }
    ibmcloud is vpc-routing-table-routes "$vid" "$rt" --output json 2>/dev/null | \
      jq -r --arg p "$PROJECT" '.[] | select(.name|startswith($p)) | "  ['"$r"' / '"$v"'] \(.name) → \(.destination) advertise=\(.advertise)"'
  done
  echo
}

detect_active() {
  local tgw_id="$1"
  local prod_conn has_deny
  prod_conn=$(ibmcloud tg connections "$tgw_id" --output json | jq -r --arg n "$CONN_VPC_PROD_LOCAL" '.[]|select(.name==$n)|.id')
  has_deny=$(ibmcloud tg prefix-filters "$tgw_id" "$prod_conn" --output json 2>/dev/null | \
    jq -r '[.[]|select(.action=="deny" and .ge==24 and .le==24)] | length')
  if [ "$has_deny" = "0" ]; then echo "prod"; else echo "dr"; fi
}

cmd_failover() {
  require_cli
  local target="${1:-}"
  local tgw_id; tgw_id=$(get_tgw_id_by_name "$TGW_LOCAL_PROD_NAME")
  [ -z "$tgw_id" ] && die "TGW Local prod missing"
  if [ -z "$target" ]; then
    local cur; cur=$(detect_active "$tgw_id")
    if [ "$cur" = "prod" ]; then target="dr"; else target="prod"; fi
    log "auto-detected current=$cur → flipping to $target"
  fi
  case "$target" in prod) target=1 ;; dr) target=3 ;; *) die "use 'prod' or 'dr'" ;; esac

  step "Starting background ping to $VSI_15_IP"
  local ping_log; ping_log=$(mktemp)
  ( ping -n -i 0.2 "$VSI_15_IP" >"$ping_log" 2>&1 ) &
  local ping_pid=$!
  trap 'kill '"$ping_pid"' 2>/dev/null || true' EXIT

  local t0=$SECONDS
  apply_scenario "$target"
  local t1=$SECONDS

  step "Waiting 30s for control-plane convergence"
  sleep 30

  kill "$ping_pid" 2>/dev/null || true
  trap - EXIT

  step "Failover summary"
  echo "  target side: $( [ $target = 1 ] && echo prod || echo dr )"
  echo "  state-change wall time: $((t1 - t0))s"
  local sent recv
  sent=$(grep -c "icmp_seq=" "$ping_log" || true)
  recv=$(grep -c "bytes from " "$ping_log" || true)
  echo "  pings: sent=$sent received=$recv lost=$((sent - recv))"
  echo "  (full ping log: $ping_log)"
}

cmd_demo() {
  require_cli
  for n in 1 2 3; do
    step "DEMO step $n"
    apply_scenario "$n"
    # TGW Local prefix-filter changes take ~60–120s to propagate through
    # Classic's routing fabric, especially when withdrawing a previously-
    # learned /24 (Classic's RIB caches aggressively). 20s (the v1 value)
    # only sufficed when filters lived on the single global TGW.
    log "waiting 120s for convergence (TGW Local filter propagation is slow)"
    sleep 120
    local b15 b20
    b15=$(curl_via_vpn "$VSI_15_IP")
    b20=$(curl_via_vpn "$VSI_20_IP")
    echo "  10.50.10.15 → '${b15}'"
    echo "  10.50.10.20 → '${b20}'"
    case "$n" in
      1) [ "$b15" = "vsi-prod-15" ] && [ "$b20" = "vsi-prod-20" ] && ok "scenario 1 PASS" || warn "scenario 1 mismatch" ;;
      2) [ "$b15" = "vsi-dr-15" ]   && [ "$b20" = "vsi-prod-20" ] && ok "scenario 2 PASS (LPM stole .15, .20 stayed on prod)" || warn "scenario 2 mismatch" ;;
      3) [ "$b15" = "vsi-dr-15" ]   && [ "$b20" = "vsi-dr-20" ]   && ok "scenario 3 PASS" || warn "scenario 3 mismatch" ;;
    esac
  done
  step "Demo complete"
}

# ============================================================================
# Teardown
# ============================================================================
cmd_teardown_dr() {
  require_cli
  warn "Teardown of T2: prod-plane VSIs, /32 routes, prod-plane subnets/SGs, PGW, RMM. Continuing in 5s — Ctrl-C to abort."
  sleep 5

  step "Delete T2 VSIs"
  delete_instance_if_exists "$REGION_PROD" "$VSI_PROD_15"
  delete_instance_if_exists "$REGION_PROD" "$VSI_PROD_20"
  delete_instance_if_exists "$REGION_DR"   "$VSI_DR_15"
  delete_instance_if_exists "$REGION_DR"   "$VSI_DR_20"
  delete_instance_if_exists "$REGION_DR"   "$VSI_RMM"

  step "Detach + delete PGW (dr-repl)"
  local vpc_dr; vpc_dr=$(get_vpc_id "$REGION_DR" "$VPC_DR" || true)
  if [ -n "$vpc_dr" ] && [ "$vpc_dr" != "null" ]; then
    target_region "$REGION_DR"
    local sub_id; sub_id=$(ibmcloud is subnet "$SUBNET_DR_REPL" --output json 2>/dev/null | jq -r '.id')
    if [ -n "$sub_id" ] && [ "$sub_id" != "null" ]; then
      ibmcloud is subnet-update "$sub_id" --no-pgw >/dev/null 2>&1 || \
        ibmcloud is subnet-update "$sub_id" --pgw '' >/dev/null 2>&1 || true
    fi
    local pgw_id; pgw_id=$(ibmcloud is public-gateway "${PROJECT}-dr-repl-pgw" --vpc "$vpc_dr" --output json 2>/dev/null | jq -r '.id')
    if [ -n "$pgw_id" ] && [ "$pgw_id" != "null" ]; then
      log "deleting pgw ${PROJECT}-dr-repl-pgw"
      ibmcloud is public-gateway-delete "$pgw_id" --force >/dev/null 2>&1 || warn "pgw delete failed"
    fi
  fi

  step "Delete /32 advertised routes + TGW advert RT"
  local v rt
  for spec in "$REGION_PROD:$VPC_PROD" "$REGION_DR:$VPC_DR"; do
    local r="${spec%%:*}" n="${spec##*:}"
    v=$(get_vpc_id "$r" "$n" || true)
    [ -z "$v" ] || [ "$v" = "null" ] && continue
    # Clear all dr-proto-prefixed routes (both default and TGW advert RTs)
    delete_routes_in_vpc "$r" "$v"
    rt=$(get_tgw_advert_rt_id "$r" "$v")
    if [ -n "$rt" ] && [ "$rt" != "null" ]; then
      for rid in $(ibmcloud is vpc-routing-table-routes "$v" "$rt" --output json 2>/dev/null | \
                    jq -r --arg p "$PROJECT" '.[]|select(.name|startswith($p))|.id'); do
        ibmcloud is vpc-routing-table-route-delete "$v" "$rt" "$rid" --force >/dev/null 2>&1 || true
      done
      log "deleting tgw advert RT $rt"
      ibmcloud is vpc-routing-table-delete "$v" "$rt" --force >/dev/null 2>&1 || \
        warn "tgw advert RT delete failed (will retry on teardown-network)"
    fi
  done

  step "Delete prod-plane subnets + SGs"
  delete_subnet_if_exists "$REGION_PROD" "$SUBNET_PROD"
  delete_subnet_if_exists "$REGION_DR"   "$SUBNET_DR"
  local vp; vp=$(get_vpc_id "$REGION_PROD" "$VPC_PROD" || true)
  [ -n "$vp" ] && [ "$vp" != "null" ] && delete_sg_if_exists "$REGION_PROD" "$vp" "$SG_PROD"
  local vd; vd=$(get_vpc_id "$REGION_DR" "$VPC_DR" || true)
  [ -n "$vd" ] && [ "$vd" != "null" ] && delete_sg_if_exists "$REGION_DR" "$vd" "$SG_DR"

  step "T2 teardown complete"
}

cmd_teardown_network() {
  require_cli

  # Refuse if T2 resources still exist (RMM VSI is the marker)
  local guard
  guard=$(ibmcloud is instances --output json 2>/dev/null | \
    jq -r --arg rmm "$VSI_RMM" '.[]|select(.name==$rmm)|.name' | head -1)
  [ -n "$guard" ] && die "T2 resources present (found $guard) — run teardown-dr first"

  warn "Teardown of T1: Classic VSI, all 3 TGWs, repl VSIs, VPCs, SSH keys. Continuing in 5s — Ctrl-C to abort."
  sleep 5

  step "Cancel Classic VSI + remove its public SG"
  delete_classic_public_sg_if_exists
  delete_classic_vsi_if_exists

  step "Delete repl VSIs"
  delete_instance_if_exists "$REGION_PROD" "$VSI_PROD_REPL_15"
  delete_instance_if_exists "$REGION_DR"   "$VSI_DR_REPL_15"

  step "Delete TGWs (Global + 2 Locals)"
  delete_tgw_if_exists "$TGW_LOCAL_PROD_NAME"
  delete_tgw_if_exists "$TGW_LOCAL_DR_NAME"
  delete_tgw_if_exists "$TGW_GLOBAL_NAME"

  step "Delete repl subnets"
  delete_subnet_if_exists "$REGION_PROD" "$SUBNET_PROD_REPL"
  delete_subnet_if_exists "$REGION_DR"   "$SUBNET_DR_REPL"

  step "Delete repl SGs"
  local vp vd
  vp=$(get_vpc_id "$REGION_PROD" "$VPC_PROD" || true)
  [ -n "$vp" ] && [ "$vp" != "null" ] && delete_sg_if_exists "$REGION_PROD" "$vp" "$SG_PROD_REPL"
  vd=$(get_vpc_id "$REGION_DR" "$VPC_DR" || true)
  [ -n "$vd" ] && [ "$vd" != "null" ] && delete_sg_if_exists "$REGION_DR" "$vd" "$SG_DR_REPL"

  step "Delete VPCs"
  delete_vpc_if_exists "$REGION_PROD" "$VPC_PROD"
  delete_vpc_if_exists "$REGION_DR"   "$VPC_DR"

  step "Delete SSH keys (VPC + Classic)"
  local kid r
  for r in "$REGION_PROD" "$REGION_DR"; do
    target_region "$r"
    kid=$(ibmcloud is keys --output json | jq -r --arg n "$KEY_NAME" '.[]|select(.name==$n)|.id' || true)
    if [ -n "$kid" ] && [ "$kid" != "null" ]; then
      ibmcloud is key-delete "$kid" --force >/dev/null 2>&1 || true
    fi
  done
  local ckid
  ckid=$(ibmcloud sl security sshkey-list 2>/dev/null | \
    awk -v l="$CLASSIC_SSH_KEY_LABEL" 'NR>1 && $2==l {print $1; exit}')
  if [ -n "$ckid" ]; then
    ibmcloud sl security sshkey-remove "$ckid" -f >/dev/null 2>&1 || true
  fi

  step "Delete resource group $RG_NAME"
  ibmcloud resource group-delete "$RG_NAME" --force >/dev/null 2>&1 || \
    warn "RG $RG_NAME not deleted (probably not empty — that's OK if reusing)"

  step "T1 teardown complete"
  log "Local SSH key kept at $KEY_PATH; $OVPN_PATH kept too. Delete manually if desired."
}

cmd_teardown() {
  cmd_teardown_dr
  cmd_teardown_network
}

# ============================================================================
# Main dispatch
# ============================================================================
usage() {
  cat <<USAGE
$PROJECT — Same-CIDR DR prototype (v2: Classic VSI VPN + 3-TGW topology)

Usage: ./dr-proto.sh <subcommand> [args]

Environment variables (override via .env):
  RMM_MODE=pretend          (default) Ubuntu VSI as stand-in for RackWare RMM
  RMM_MODE=catalog          deploy real RackWare DR catalog tile (paid/paygo)
  RMM_MODE=none             skip RMM VSI entirely
  CLASSIC_DATACENTER=fra02  (default) Classic Infrastructure datacenter
  CLASSIC_VSI_FLAVOR=B1_1X4X25  (default) 1vCPU/4GB/25GB
  CLASSIC_VPN_PORT=1194     (default) OpenVPN port
  CLASSIC_VPN_CLIENT_POOL=10.8.0.0/24  (default) OpenVPN client IP pool

Subcommands:
  build-network                 RG, 3 TGWs, VPCs, repl subnets/SGs/VSIs,
                                Classic VSI w/ OpenVPN (~25 min). Writes $OVPN_PATH.
  test-network                  Ping repl VSIs + cross-region prod↔dr via TGW Global
  build-dr                      T2 overlay: prod-plane subnets/SGs/VSIs, RMM, /32 routes
  scenario <1|2|3>              Apply prefix filters on the local gateways:
                                  1 = prod /24 only (DR silent)
                                  2 = prod /24 + DR /32 for .15 (LPM steals .15)
                                  3 = DR /24 only (prod silent)
  test                          curl prod-plane IPs + TGW Global route report
  failover [prod|dr]            Flip to scenario 1 or 3 (auto-toggle if no arg)
  demo                          Walk scenarios 1 → 2 → 3 with PASS/FAIL assertions
  status                        Show all 3 TGWs, Classic VSI, VPCs, VSIs, filters
  teardown-dr                   Remove T2-only resources (idempotent)
  teardown-network              Remove T1 (TGWs, Classic VSI, repl VSIs, VPCs, keys)
  teardown                      Composed teardown-dr + teardown-network

Approximate cost: Classic VSI ~\$1.50/day + 3 TGWs ~\$3.60/day + idle compute ~\$5/day ≈ \$10–12/day.
USAGE
}

main() {
  [ $# -eq 0 ] && { usage; exit 1; }
  local cmd="$1"; shift
  case "$cmd" in
    build-network)    cmd_build_network "$@" ;;
    test-network)     cmd_test_network "$@" ;;
    build-dr)         cmd_build_dr "$@" ;;
    status)           cmd_status "$@" ;;
    scenario)         apply_scenario "$@" ;;
    test)             cmd_test "$@" ;;
    failover)         cmd_failover "$@" ;;
    demo)             cmd_demo "$@" ;;
    teardown-dr)      cmd_teardown_dr "$@" ;;
    teardown-network) cmd_teardown_network "$@" ;;
    teardown)         cmd_teardown "$@" ;;
    -h|--help|help)   usage ;;
    *) echo "unknown subcommand: $cmd"; usage; exit 1 ;;
  esac
}

main "$@"
