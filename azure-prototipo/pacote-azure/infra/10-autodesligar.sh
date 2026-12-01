#!/usr/bin/env bash
# Muda ou desliga a desalocação automática diária de VMs.
# Use ANTES de uma medição longa que vai passar das 23h (Brasília), para ela não ser interrompida.
# Uso: ./10-autodesligar.sh 0500 tg-tdx tg-base-intel   (novo horário, em UTC: 0500 = 2h de Brasília)
#      ./10-autodesligar.sh off  tg-tdx                  (remove; DESALOQUE manualmente depois!)
cd "$(dirname "$0")" && source ./config.sh
require_az
[[ $# -ge 2 ]] || die "uso: $0 <HHMM em UTC | off> <vms...>"
hora=$1; shift
check_args "$@"
mapfile -t alvos < <(expand_targets "$@")
for vm in "${alvos[@]}"; do
  if [[ "$hora" == "off" ]]; then
    az vm auto-shutdown -g "$RG" -n "$vm" --off -o none && warn "$vm SEM desalocação automática"
  else
    [[ "$hora" =~ ^[0-2][0-9][0-5][0-9]$ ]] || die "horário inválido: $hora (use HHMM, em UTC)"
    az vm auto-shutdown -g "$RG" -n "$vm" --time "$hora" -o none && log "$vm: desalocação automática às $hora UTC"
  fi
done
