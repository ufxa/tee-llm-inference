# TwinGuard: configuração comum a todos os scripts de infraestrutura.
# Ajuste os valores marcados com "AJUSTE" antes de rodar qualquer script.

# Assinatura Azure (nome ou ID). Vazio = usa a assinatura padrão do `az login`.
SUBSCRIPTION=""                                   # AJUSTE (opcional)

RG="rg-twinguard-tee"
# East US: região dos EUA que tem a série DCesv6 (TDX) e todas as outras SKUs do plano.
LOCATION="eastus"
VNET="vnet-tg"
SUBNET="snet-tg"
NSG="nsg-tg"
ADMIN_USER="twinguard"

# Chave pública SSH que vai entrar nas VMs. Para incluir vários pesquisadores,
# junte as chaves num só arquivo (uma por linha).
SSH_PUBKEY="$HOME/.ssh/id_ed25519.pub"            # AJUSTE
# Chave privada correspondente (usada por 08-enviar-scripts.sh e 09-coletar.sh).
SSH_KEY="${SSH_PUBKEY%.pub}"

# IP (ou faixa CIDR) liberado para SSH. Vazio = detecta o IP público desta máquina.
ALLOWED_SSH_CIDR=""                               # AJUSTE se a equipe usar outro IP

# Imagens. Confira a de CVM com ./00-preflight.sh antes de criar as VMs.
IMAGE_CVM="Canonical:ubuntu-24_04-lts:cvm:latest"
IMAGE_STD="Canonical:ubuntu-24_04-lts:server:latest"
# Alternativa caso a de cima não exista na região:
# IMAGE_CVM="Canonical:0001-com-ubuntu-confidential-vm-jammy:22_04-lts-cvm:latest"

OS_DISK_GB=64
DISK_SKU="StandardSSD_LRS"

# Desligamento (desalocação) automático diário, em UTC. 0200 UTC = 23h em Brasília.
# Rede de segurança caso alguém esqueça uma VM ligada. Vazio = desativa.
AUTO_SHUTDOWN_UTC="0200"

# Nome da VM -> "SKU|tipo|controlador de disco|papel"
#   tipo:  cvm = Confidential VM; tl = Trusted Launch (VM comum); std = Standard (sem Trusted Launch)
#   disco: auto = o 02-criar-vm.sh consulta a Azure e usa NVMe se a SKU e a imagem suportarem; senão SCSI
declare -A VMS=(
  [tg-tdx]="Standard_DC8es_v6|cvm|auto|TEE Intel TDX (Emerald Rapids)"
  [tg-base-intel]="Standard_D8s_v6|tl|auto|Baseline do TDX (Emerald Rapids, sem TEE)"
  [tg-snp]="Standard_DC8as_v5|cvm|auto|TEE AMD SEV-SNP (Milan)"
  [tg-base-amd]="Standard_D8as_v5|tl|auto|Baseline do SNP (Milan, sem TEE)"
  [tg-audit-tdx]="Standard_DC2es_v6|cvm|auto|Audit Agent TDX"
  [tg-audit-snp]="Standard_DC2as_v5|cvm|auto|Audit Agent SNP"
  [tg-sgx]="Standard_DC8s_v3|std|auto|TEE Intel SGX (Ice Lake), Fase 6 opcional"
  [tg-base-sgx]="Standard_D8s_v5|std|auto|Baseline do SGX (Ice Lake, sem TEE), Fase 6 opcional"
)
# SGX: a família DCsv3 não aceita Trusted Launch, por isso tg-sgx e sua baseline usam Standard.
VM_ORDER=(tg-tdx tg-base-intel tg-snp tg-base-amd tg-audit-tdx tg-audit-snp tg-sgx tg-base-sgx)
PILOT_VMS=(tg-tdx tg-snp)
MAIN_VMS=(tg-tdx tg-base-intel tg-snp tg-base-amd tg-audit-tdx tg-audit-snp)

# A cota necessária é calculada pelo 00-preflight.sh a partir das VMs acima.

TAGS=(projeto=twinguard)

# ---------------------------------------------------------------------------
set -euo pipefail

log()  { printf '\033[1;34m[twinguard]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[aviso]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[erro]\033[0m %s\n' "$*" >&2; exit 1; }

require_az() {
  command -v az >/dev/null || die "Azure CLI (az) não encontrado. Instale: https://learn.microsoft.com/cli/azure/install-azure-cli"
  az account show >/dev/null 2>&1 || die "Faça login antes: az login"
  if [[ -n "$SUBSCRIPTION" ]]; then
    az account set --subscription "$SUBSCRIPTION"
  fi
}

vm_field() {  # vm_field <nome> <1=sku|2=tipo|3=disco|4=papel>
  local spec="${VMS[$1]:-}"
  [[ -n "$spec" ]] || die "VM desconhecida: $1 (válidas: ${VM_ORDER[*]})"
  cut -d'|' -f"$2" <<<"$spec"
}

expand_targets() {  # converte piloto/principais/todas em nomes de VM, um por linha
  local a
  for a in "$@"; do
    case "$a" in
      piloto)     printf '%s\n' "${PILOT_VMS[@]}" ;;
      principais) printf '%s\n' "${MAIN_VMS[@]}" ;;
      todas)      printf '%s\n' "${VM_ORDER[@]}" ;;
      *)          vm_field "$a" 1 >/dev/null; printf '%s\n' "$a" ;;
    esac
  done
}

vm_public_ip() {
  az vm show -d -g "$RG" -n "$1" --query publicIps -o tsv
}

ssh_opts=(-i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=30
          -o UserKnownHostsFile="$(dirname "${BASH_SOURCE[0]}")/known_hosts_twinguard")

check_args() {  # aborta (no shell atual) se algum argumento não for VM válida nem atalho
  local a
  for a in "$@"; do
    case "$a" in piloto|principais|todas) ;; *) vm_field "$a" 1 >/dev/null ;; esac
  done
}

# Arquivo com as imagens fixadas (mesma versão exata em todas as VMs). Criado pelo 02-criar-vm.sh.
IMAGE_LOCK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/imagens-fixadas.txt"
RESULTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/resultados"
