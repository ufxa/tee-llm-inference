#!/usr/bin/env bash
# Confere, sem criar nada: login, cota de vCPU, disponibilidade dos SKUs e imagens.
cd "$(dirname "$0")" && source ./config.sh
require_az

log "Assinatura em uso:"
az account show --query "{nome:name, id:id}" -o table

[[ -f "$SSH_PUBKEY" ]] || warn "Chave SSH não encontrada em $SSH_PUBKEY (ajuste SSH_PUBKEY no config.sh)"

log "Cota de vCPU em $LOCATION (família consultada na própria Azure):"
usage=$(az vm list-usage --location "$LOCATION" --query "[].[name.value, currentValue, limit]" -o tsv)
declare -A NEED=() FASE=()
total_need=0
for vm in "${VM_ORDER[@]}"; do
  sku=$(vm_field "$vm" 1)
  fam=$(az vm list-skus --location "$LOCATION" --size "$sku" --resource-type virtualMachines \
          --query "[?name=='$sku'] | [0].family" -o tsv 2>/dev/null)
  [[ -n "$fam" ]] || { warn "$sku: família não encontrada em $LOCATION"; continue; }
  vcpu=$(sed -E 's/^Standard_[A-Z]+([0-9]+).*/\1/' <<<"$sku")
  NEED[$fam]=$(( ${NEED[$fam]:-0} + vcpu ))
  if [[ " ${MAIN_VMS[*]} " == *" $vm "* ]]; then total_need=$(( total_need + vcpu )); FASE[$fam]="${FASE[$fam]:-principal}"; else FASE[$fam]="${FASE[$fam]:-só SGX}"; fi
done
printf '  %-24s %6s %7s %11s\n' familia uso limite necessario
for fam in "${!NEED[@]}"; do
  linha=$(awk -v f="$fam" 'tolower($1)==tolower(f)' <<<"$usage")
  uso=$(cut -f2 <<<"$linha"); lim=$(cut -f3 <<<"$linha"); need=${NEED[$fam]}
  status="OK"; [[ -z "$lim" ]] && status="?"; [[ -n "$lim" && $(( lim - ${uso:-0} )) -lt $need ]] && status="PEDIR AUMENTO"
  printf '  %-24s %6s %7s %11s  %s (%s)\n' "$fam" "${uso:--}" "${lim:--}" "$need" "$status" "${FASE[$fam]}"
done
read -r tuso tlim < <(awk '$1=="cores"{print $2, $3}' <<<"$usage") || true
st="OK"; [[ -n "${tlim:-}" && $(( tlim - ${tuso:-0} )) -lt $total_need ]] && st="PEDIR AUMENTO (ou ligar as VMs em sequência)"
echo "  Total Regional vCPUs: uso ${tuso:-?} / limite ${tlim:-?}; necessário $total_need com as 6 principais ligadas juntas: $st"

log "Disponibilidade dos SKUs em $LOCATION (restrições vazias = pode criar):"
for vm in "${VM_ORDER[@]}"; do
  sku=$(vm_field "$vm" 1)
  out=$(az vm list-skus --location "$LOCATION" --size "$sku" --resource-type virtualMachines \
        --query "[?name=='$sku'].{sku:name, restricoes:join(',', restrictions[].reasonCode)}" -o tsv)
  if [[ -z "$out" ]]; then warn "$vm: $sku NÃO existe em $LOCATION"; else printf '  %-14s %s\n' "$vm" "$out"; fi
done

log "Imagens:"
for img in "$IMAGE_CVM" "$IMAGE_STD"; do
  IFS=: read -r pub offer sku _ <<<"$img"
  n=$(az vm image list --location "$LOCATION" --publisher "$pub" --offer "$offer" --sku "$sku" --all \
        --query "length([?sku=='$sku'])" -o tsv 2>/dev/null || echo 0)
  if [[ "${n:-0}" -gt 0 ]]; then
    urn=$(az vm image list --location "$LOCATION" --publisher "$pub" --offer "$offer" --sku "$sku" --all \
            --query "sort_by([?sku=='$sku'], &version)[-1].urn" -o tsv)
    ctrl=$(az vm image show --urn "$urn" --query "features[?name=='DiskControllerTypes'].value | [0]" -o tsv 2>/dev/null || true)
    printf '  OK      %s  (versão mais recente: %s; discos: %s)\n' "$img" "$urn" "${ctrl:-SCSI}"
  else
    warn "imagem não encontrada: $img"
    warn "liste as opções: az vm image list --publisher Canonical --offer ubuntu-24_04-lts --all -o table --location $LOCATION"
  fi
done

log "Preflight concluído. Cota insuficiente: Portal > Quotas > Compute > região $LOCATION."
