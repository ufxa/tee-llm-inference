#!/usr/bin/env bash
# Mostra as VMs do projeto, estado (ligada/desalocada), tamanho e IPs.
cd "$(dirname "$0")" && source ./config.sh
require_az
az vm list -g "$RG" -d \
  --query "[].{vm:name, estado:powerState, sku:hardwareProfile.vmSize, ip_publico:publicIps, ip_privado:privateIps}" \
  -o table
ligadas=$(az vm list -g "$RG" -d --query "length([?powerState=='VM running'])" -o tsv)
echo
if [[ "${ligadas:-0}" -gt 0 ]]; then
  warn "$ligadas VM(s) LIGADA(S), cobrando por hora. Ao terminar: ./09-coletar.sh <vm> e ./04-desalocar.sh <vm>"
else
  log "Nenhuma VM ligada."
fi
