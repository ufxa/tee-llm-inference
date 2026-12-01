#!/usr/bin/env bash
# Copia ~/tg/resultados/<vm>/ de cada VM para resultados/<vm>/ e confere os hashes.
# Rode ao FIM DE TODA SESSÃO, antes de desalocar.
# Uso: ./09-coletar.sh tg-tdx tg-base-intel   ou   ./09-coletar.sh principais
cd "$(dirname "$0")" && source ./config.sh
require_az
[[ $# -gt 0 ]] || die "informe as VMs"
check_args "$@"
mapfile -t alvos < <(expand_targets "$@")
falhas=()
for vm in "${alvos[@]}"; do
  ip=$(vm_public_ip "$vm" 2>/dev/null || true)
  if [[ -z "$ip" ]]; then warn "$vm sem IP público (desalocada ou inexistente); pulando"; continue; fi
  if ! ssh "${ssh_opts[@]}" "$ADMIN_USER@$ip" true; then
    warn "$vm: SSH FALHOU ($ip). NÃO desaloque nem apague antes de resolver."
    warn "  causas: seu IP mudou (ajuste a regra do NSG) ou a VM foi recriada (apague a linha de $ip em infra/known_hosts_twinguard)"
    falhas+=("$vm"); continue
  fi
  if ! ssh "${ssh_opts[@]}" "$ADMIN_USER@$ip" "test -d ~/tg/resultados/$vm"; then
    warn "$vm: ainda não há ~/tg/resultados/$vm na VM (nada medido?)"; continue
  fi
  dest="$RESULTS_DIR/$vm"; mkdir -p "$dest"
  log "Coletando $vm ($ip)"
  if ssh "${ssh_opts[@]}" "$ADMIN_USER@$ip" \
       "cd ~/tg/resultados/$vm && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 -r sha256sum > SHA256SUMS" \
     && scp "${ssh_opts[@]}" -r -q "$ADMIN_USER@$ip:tg/resultados/$vm/." "$dest/" \
     && (cd "$dest" && sha256sum --quiet -c SHA256SUMS); then
    log "$vm: $(wc -l < "$dest/SHA256SUMS") arquivos conferidos em resultados/$vm/"
  else
    warn "$vm: cópia ou hash FALHOU; repita antes de desalocar"; falhas+=("$vm")
  fi
done
(( ${#falhas[@]} == 0 )) || die "coleta incompleta: ${falhas[*]}"
