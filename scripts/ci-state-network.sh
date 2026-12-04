#!/usr/bin/env bash
set -euo pipefail

case "${1:?Expected open or close}" in
  open)
    settings="$(az storage account show --name "$STATE_STORAGE_ACCOUNT" --resource-group "$STATE_RESOURCE_GROUP" \
      --query '[publicNetworkAccess,networkRuleSet.defaultAction,allowSharedKeyAccess,allowBlobPublicAccess]' -o json)"
    python3 -c 'import json,sys; values=json.loads(sys.argv[1]); sys.exit("State storage must permit firewalled public access, deny unmatched IPs, and disable shared keys/public blobs.") if values != ["Enabled","Deny",False,False] else None' "$settings"
    ip="$(curl --fail --silent --show-error --connect-timeout 10 --max-time 30 https://api.ipify.org)"
    python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$ip"
    existing="$(az storage account network-rule list --account-name "$STATE_STORAGE_ACCOUNT" --resource-group "$STATE_RESOURCE_GROUP" \
      --query "length(ipRules[?ipAddressOrRange=='$ip'])" -o tsv)"
    if [ "$existing" = "0" ]; then
      az storage account network-rule add --account-name "$STATE_STORAGE_ACCOUNT" \
        --resource-group "$STATE_RESOURCE_GROUP" --ip-address "$ip" -o none
      printf 'STATE_IP_ADDED=1\nSTATE_RUNNER_IP=%s\n' "$ip" >> "$GITHUB_ENV"
    fi
    for attempt in $(seq 1 12); do
      if az storage container show --account-name "$STATE_STORAGE_ACCOUNT" \
        --name "$STATE_CONTAINER" --auth-mode login -o none; then
        exit 0
      fi
      echo "Waiting for state-storage network/RBAC propagation ($attempt/12)." >&2
      sleep 10
    done
    echo "State storage is still inaccessible; stopping without initializing Terraform." >&2
    exit 1
    ;;
  close)
    if [ "${STATE_IP_ADDED:-0}" = "1" ]; then
      az storage account network-rule remove --account-name "$STATE_STORAGE_ACCOUNT" \
        --resource-group "$STATE_RESOURCE_GROUP" --ip-address "$STATE_RUNNER_IP" -o none
    fi
    ;;
  *)
    echo "Expected open or close." >&2
    exit 2
    ;;
esac
