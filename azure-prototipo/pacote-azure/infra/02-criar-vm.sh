#!/usr/bin/env bash
# Cria uma ou mais VMs.
# Uso: ./02-criar-vm.sh tg-tdx tg-snp      (VMs específicas)
#      ./02-criar-vm.sh piloto             (tg-tdx e tg-snp)
#      ./02-criar-vm.sh principais         (as 6 VMs de TDX, SNP e Audit Agent)
#      ./02-criar-vm.sh todas              (as 8, incluindo SGX)
# Garantias:
#  - a mesma versão exata de imagem em todas as VMs (fixada em imagens-fixadas.txt);
#  - controlador de disco escolhido pela capacidade real da SKU e da imagem (sem tentativa e erro);
#  - se a criação falhar, apaga VM, placa de rede, IP e disco daquela VM (nada fica cobrando);
#  - NIC e disco são apagados junto com a VM (--*-delete-option Delete).
cd "$(dirname "$0")" && source ./config.sh
require_az

[[ $# -gt 0 ]] || die "informe as VMs: ${VM_ORDER[*]} | piloto | principais | todas"
[[ -f "$SSH_PUBKEY" ]] || die "chave SSH não encontrada: $SSH_PUBKEY"
check_args "$@"
mapfile -t targets < <(expand_targets "$@")
az network vnet show -g "$RG" -n "$VNET" -o none 2>/dev/null || die "rede não encontrada; rode ./01-rede.sh antes"

fase="medicao"; [[ "$*" == "piloto" ]] && fase="piloto"

# --- imagens fixadas ---------------------------------------------------------
resolver_imagem() {  # URN com :latest -> URN com a versão mais recente concreta
  local pub offer sku
  IFS=: read -r pub offer sku _ <<<"$1"
  az vm image list --location "$LOCATION" --publisher "$pub" --offer "$offer" --sku "$sku" --all \
    --query "sort_by([?sku=='$sku'], &version)[-1].urn" -o tsv
}
if [[ ! -f "$IMAGE_LOCK" ]]; then
  log "Fixando a versão das imagens (vale para todas as VMs deste experimento)"
  cvm=$(resolver_imagem "$IMAGE_CVM"); std=$(resolver_imagem "$IMAGE_STD")
  [[ -n "$cvm" && -n "$std" ]] || die "não consegui resolver as imagens; rode ./00-preflight.sh"
  printf 'CVM=%s\nSTD=%s\n' "$cvm" "$std" > "$IMAGE_LOCK"
fi
IMG_CVM=$(sed -n 's/^CVM=//p' "$IMAGE_LOCK"); IMG_STD=$(sed -n 's/^STD=//p' "$IMAGE_LOCK")
log "Imagens: CVM=$IMG_CVM  STD=$IMG_STD"

declare -A IMG_CTRL=()
ctrl_imagem() {  # tipos de controlador que a imagem suporta (vazio = só SCSI)
  local urn=$1
  if [[ -z "${IMG_CTRL[$urn]+x}" ]]; then
    IMG_CTRL[$urn]=$(az vm image show --urn "$urn" \
      --query "features[?name=='DiskControllerTypes'].value | [0]" -o tsv 2>/dev/null || true)
  fi
  printf '%s' "${IMG_CTRL[$urn]}"
}
escolher_ctrl() {  # escolher_ctrl <sku> <urn>  ->  NVMe ou SCSI
  local sku=$1 urn=$2 caps img
  caps=$(az vm list-skus --location "$LOCATION" --size "$sku" --resource-type virtualMachines \
    --query "[?name=='$sku'] | [0].capabilities[?name=='DiskControllerTypes'].value | [0]" -o tsv)
  [[ -n "$caps" ]] || caps="SCSI"
  img=$(ctrl_imagem "$urn")
  if [[ "$caps" == *NVMe* && "$img" == *NVMe* ]]; then echo NVMe
  elif [[ "$caps" == *SCSI* ]]; then echo SCSI
  else die "$sku só aceita '$caps' e a imagem $urn só aceita '${img:-SCSI}'"
  fi
}

limpar_vm() {  # remove tudo o que pertence a uma VM (usado quando a criação falha)
  local vm=$1
  warn "limpando restos de $vm (VM, placa de rede, IP, disco)"
  az vm delete -g "$RG" -n "$vm" --yes -o none 2>/dev/null || true
  az network nic delete -g "$RG" -n "${vm}VMNic" -o none 2>/dev/null || true
  az network public-ip delete -g "$RG" -n "${vm}-ip" -o none 2>/dev/null || true
  az disk delete -g "$RG" -n "${vm}-osdisk" --yes -o none 2>/dev/null || true
}

criar() {  # criar <vm>
  local vm=$1 sku tipo urn ctrl
  sku=$(vm_field "$vm" 1); tipo=$(vm_field "$vm" 2)
  if [[ "$tipo" == "cvm" ]]; then urn=$IMG_CVM; else urn=$IMG_STD; fi
  ctrl=$(escolher_ctrl "$sku" "$urn") || return 1
  log "Criando $vm ($sku, $(vm_field "$vm" 4), disco $ctrl)"
  local args=(-g "$RG" -n "$vm" --location "$LOCATION" --size "$sku" --image "$urn"
          --storage-sku "$DISK_SKU" --os-disk-size-gb "$OS_DISK_GB" --os-disk-name "${vm}-osdisk"
          --os-disk-delete-option Delete --nic-delete-option Delete
          --admin-username "$ADMIN_USER" --ssh-key-values "$SSH_PUBKEY" --authentication-type ssh
          --vnet-name "$VNET" --subnet "$SUBNET" --nsg "" --public-ip-sku Standard
          --public-ip-address "${vm}-ip" --disk-controller-type "$ctrl"
          --tags "${TAGS[@]}" "fase=$fase" "papel=$vm" -o none)
  case "$tipo" in
    cvm) az vm create "${args[@]}" --enable-secure-boot true --enable-vtpm true \
           --security-type ConfidentialVM --os-disk-security-encryption-type VMGuestStateOnly ;;
    tl)  az vm create "${args[@]}" --enable-secure-boot true --enable-vtpm true --security-type TrustedLaunch ;;
    std) az vm create "${args[@]}" --security-type Standard ;;
    *)   die "tipo inválido para $vm: $tipo (use cvm, tl ou std)" ;;
  esac
}

falhas=()
for vm in "${targets[@]}"; do
  if az vm show -g "$RG" -n "$vm" -o none 2>/dev/null; then
    warn "$vm já existe; pulando (use ./03-ligar.sh $vm para ligar)"
    continue
  fi
  if ! criar "$vm"; then
    limpar_vm "$vm"
    falhas+=("$vm")
    warn "$vm NÃO foi criada. Causas comuns: cota, falta de capacidade na região, imagem. Veja o erro acima."
    continue
  fi
  mkdir -p "$RESULTS_DIR/$vm"
  az vm show -g "$RG" -n "$vm" --query "{vm:name, sku:hardwareProfile.vmSize, seguranca:securityProfile.securityType, disco:storageProfile.diskControllerType, imagem:storageProfile.imageReference.exactVersion, regiao:location}" \
    -o json > "$RESULTS_DIR/$vm/vm-info.json"
  log "$vm criada: $(tr -d '\n ' < "$RESULTS_DIR/$vm/vm-info.json")"
  if [[ -n "$AUTO_SHUTDOWN_UTC" ]]; then
    if az vm auto-shutdown -g "$RG" -n "$vm" --time "$AUTO_SHUTDOWN_UTC" -o none; then
      log "$vm: desalocação automática diária às $AUTO_SHUTDOWN_UTC UTC"
    else
      warn "$vm está SEM desalocação automática. Lembre-se de desalocar manualmente."
    fi
  fi
done

./05-status.sh
if (( ${#falhas[@]} )); then
  die "não criadas: ${falhas[*]} (as outras foram criadas e ESTÃO LIGADAS)"
fi
log "Próximos passos: ./06-verificar-tee.sh ${targets[*]}   e   ./08-enviar-scripts.sh ${targets[*]}"
warn "VMs ligadas cobram por hora. Ao terminar: ./04-desalocar.sh <vm>"
