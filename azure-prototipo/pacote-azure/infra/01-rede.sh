#!/usr/bin/env bash
# Cria resource group, VNet, sub-rede e NSG (SSH só a partir do IP da equipe).
cd "$(dirname "$0")" && source ./config.sh
require_az

cidr="$ALLOWED_SSH_CIDR"
if [[ -z "$cidr" ]]; then
  cidr="$(curl -fsS https://api.ipify.org)/32" || die "Não consegui detectar o IP público; defina ALLOWED_SSH_CIDR no config.sh"
  log "IP detectado para liberar SSH: $cidr"
fi

log "Registrando o provedor de desligamento automático (Microsoft.DevTestLab)"
az provider register -n Microsoft.DevTestLab --wait -o none || warn "não consegui registrar Microsoft.DevTestLab; o desligamento automático pode falhar"

log "Resource group $RG ($LOCATION)"
az group create -n "$RG" -l "$LOCATION" --tags "${TAGS[@]}" -o none

log "NSG $NSG com SSH liberado só para $cidr"
az network nsg create -g "$RG" -n "$NSG" -l "$LOCATION" -o none
az network nsg rule create -g "$RG" --nsg-name "$NSG" -n allow-ssh-equipe \
  --priority 100 --direction Inbound --access Allow --protocol Tcp \
  --source-address-prefixes "$cidr" --destination-port-ranges 22 -o none

log "VNet $VNET / sub-rede $SUBNET"
az network vnet create -g "$RG" -n "$VNET" -l "$LOCATION" \
  --address-prefixes 10.20.0.0/16 --subnet-name "$SUBNET" --subnet-prefixes 10.20.1.0/24 -o none
az network vnet subnet update -g "$RG" --vnet-name "$VNET" -n "$SUBNET" --network-security-group "$NSG" -o none

log "Rede pronta. Para trocar o IP liberado depois:"
echo "  az network nsg rule update -g $RG --nsg-name $NSG -n allow-ssh-equipe --source-address-prefixes <NOVO_IP>/32"
