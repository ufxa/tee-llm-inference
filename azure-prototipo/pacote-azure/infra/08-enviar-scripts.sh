#!/usr/bin/env bash
# Copia a pasta vm/ (scripts de medição e prompts.jsonl) para ~/tg/ nas VMs.
# Uso: ./08-enviar-scripts.sh tg-tdx tg-base-intel   ou   ./08-enviar-scripts.sh piloto|principais
cd "$(dirname "$0")" && source ./config.sh
require_az
[[ $# -gt 0 ]] || die "informe as VMs"
check_args "$@"
[[ -f ../vm/prompts.jsonl ]] || warn "vm/prompts.jsonl não existe: setup-vm.sh vai parar no passo 4 (gere com analise/preparar_prompts.py)"
mapfile -t alvos < <(expand_targets "$@")
falhas=()
for vm in "${alvos[@]}"; do
  ip=$(vm_public_ip "$vm" 2>/dev/null || true)
  [[ -n "$ip" ]] || { warn "$vm sem IP público (está ligada?)"; falhas+=("$vm"); continue; }
  log "Enviando vm/ para $vm ($ip):~/tg/"
  if ssh "${ssh_opts[@]}" "$ADMIN_USER@$ip" "mkdir -p ~/tg" \
     && scp "${ssh_opts[@]}" -r -q ../vm/. "$ADMIN_USER@$ip:tg/" \
     && ssh "${ssh_opts[@]}" "$ADMIN_USER@$ip" "echo '$vm' > ~/tg/NOME_VM && chmod +x ~/tg/*.sh ~/tg/*.py && ls ~/tg"; then
    log "$vm: ok"
  else
    warn "$vm: envio FALHOU (SSH? seu IP mudou?)"; falhas+=("$vm")
  fi
done
(( ${#falhas[@]} == 0 )) || die "envio incompleto: ${falhas[*]}"
log "Pronto. Na VM: cd ~/tg && ./setup-vm.sh"
