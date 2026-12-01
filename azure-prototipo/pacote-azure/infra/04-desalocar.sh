#!/usr/bin/env bash
# Desaloca VMs (para de cobrar CPU/RAM; o disco continua, custo pequeno) e CONFERE que desalocaram.
# Desligar pelo Linux (shutdown) NÃO para a cobrança: use este script.
# Uso: ./04-desalocar.sh tg-tdx [tg-snp ...]   ou   ./04-desalocar.sh todas
cd "$(dirname "$0")" && source ./config.sh
require_az
[[ $# -gt 0 ]] || die "informe as VMs ou 'todas'"
check_args "$@"
existentes=$(az vm list -g "$RG" --query "[].name" -o tsv)   # falha aqui interrompe (set -e)
if [[ "$1" == "todas" ]]; then
  mapfile -t alvos <<<"$existentes"
else
  mapfile -t alvos < <(expand_targets "$@")
fi
pedidos=()
for vm in "${alvos[@]}"; do
  [[ -n "$vm" ]] || continue
  if ! grep -qx "$vm" <<<"$existentes"; then warn "$vm não existe; pulando"; continue; fi
  log "Desalocando $vm"
  if az vm deallocate -g "$RG" -n "$vm" --no-wait -o none; then pedidos+=("$vm"); else warn "pedido de desalocação de $vm FALHOU"; fi
done
(( ${#pedidos[@]} )) || { warn "nenhuma VM para desalocar"; ./05-status.sh; exit 0; }

log "Conferindo (até 15 min)..."
pendentes=("${pedidos[@]}")
for _ in $(seq 1 90); do
  resta=()
  for vm in "${pendentes[@]}"; do
    st=$(az vm get-instance-view -g "$RG" -n "$vm" \
          --query "instanceView.statuses[?starts_with(code,'PowerState/')].code | [0]" -o tsv 2>/dev/null || echo "?")
    [[ "$st" == "PowerState/deallocated" ]] || resta+=("$vm")
  done
  pendentes=("${resta[@]}")
  (( ${#pendentes[@]} )) || break
  sleep 10
done
./05-status.sh
(( ${#pendentes[@]} == 0 )) || die "ATENÇÃO: ainda NÃO desalocadas: ${pendentes[*]}. Rode de novo ou desaloque pelo portal."
log "Todas desalocadas: ${pedidos[*]}"
