#!/usr/bin/env bash
# Confere, de fora, se cada VM tem o TEE esperado (sem precisar de SSH).
# Salva a saída em resultados/<vm>/verificacao-tee.txt.
# Uso: ./06-verificar-tee.sh tg-tdx [tg-snp ...]   ou   ./06-verificar-tee.sh todas
cd "$(dirname "$0")" && source ./config.sh
require_az
[[ $# -gt 0 ]] || die "informe as VMs ou 'todas'"
check_args "$@"
if [[ "$1" == "todas" ]]; then
  lista=$(az vm list -g "$RG" -d --query "[?powerState=='VM running'].name" -o tsv)
  mapfile -t alvos <<<"$lista"
else
  mapfile -t alvos < <(expand_targets "$@")
fi
falhas=()
for vm in "${alvos[@]}"; do
  [[ -n "$vm" ]] || continue
  mkdir -p "$RESULTS_DIR/$vm"
  log "Verificando $vm ($(vm_field "$vm" 4))"
  if az vm run-command invoke -g "$RG" -n "$vm" --command-id RunShellScript \
       --scripts @../vm/verificar-tee-na-vm.sh --query "value[0].message" -o tsv \
       > "$RESULTS_DIR/$vm/verificacao-tee.txt"; then
    cat "$RESULTS_DIR/$vm/verificacao-tee.txt"
    tipo=$(vm_field "$vm" 2)
    if [[ "$tipo" == "cvm" ]] && ! grep -qi "Memory Encryption Features active" "$RESULTS_DIR/$vm/verificacao-tee.txt"; then
      warn "$vm é Confidential VM mas a criptografia de memória NÃO apareceu. Não meça antes de entender por quê."
      falhas+=("$vm")
    fi
  else
    warn "$vm: verificação falhou (VM desalocada?)"; falhas+=("$vm")
  fi
  echo
done
(( ${#falhas[@]} == 0 )) || die "verificar: ${falhas[*]}"
log "Saídas salvas em resultados/<vm>/verificacao-tee.txt"
