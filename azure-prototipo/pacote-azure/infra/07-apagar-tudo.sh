#!/usr/bin/env bash
# APAGA o resource group inteiro: VMs, discos, IPs e rede. Não tem volta.
# Rode só quando a equipe confirmar que os resultados já foram copiados (09-coletar.sh).
cd "$(dirname "$0")" && source ./config.sh
require_az

log "Resultados locais já coletados (resultados/):"
find "$RESULTS_DIR" -name '*.csv' -printf '  %P (%s bytes)\n' 2>/dev/null | sort || true
echo
log "Recursos que serão apagados em $RG:"
az resource list -g "$RG" --query "[].{nome:name, tipo:type}" -o table
echo
read -r -p "Digite o nome do resource group ($RG) para confirmar: " resp
[[ "$resp" == "$RG" ]] || die "Cancelado."
log "Apagando (leva alguns minutos; não feche o terminal)..."
az group delete -n "$RG" --yes
if az group exists -n "$RG" | grep -q true; then
  die "o resource group ainda existe; confira no portal"
fi
log "Tudo apagado. Nada mais está cobrando neste resource group."
