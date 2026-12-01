#!/usr/bin/env bash
# Liga VMs já criadas (que estavam desalocadas). Sempre mostra o estado no final.
# Uso: ./03-ligar.sh tg-tdx [tg-snp ...]   ou   ./03-ligar.sh piloto|principais
cd "$(dirname "$0")" && source ./config.sh
require_az
[[ $# -gt 0 ]] || die "informe as VMs: ${VM_ORDER[*]} | piloto | principais"
check_args "$@"
mapfile -t alvos < <(expand_targets "$@")
falhas=()
for vm in "${alvos[@]}"; do
  log "Ligando $vm"
  az vm start -g "$RG" -n "$vm" -o none || { warn "$vm não ligou (capacidade? cota? não existe?)"; falhas+=("$vm"); }
done
./05-status.sh
(( ${#falhas[@]} == 0 )) || die "não ligaram: ${falhas[*]} (as outras ESTÃO LIGADAS)"
