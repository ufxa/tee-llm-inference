#!/usr/bin/env bash
# Setup padronizado de uma VM do TwinGuard. Rode na VM, como o usuário twinguard:
#   cd ~/tg && ./setup-vm.sh
# Nas VMs do Audit Agent (tg-audit-*) faz só o modo leve: pacotes, registro e checagem do TEE.
# Idempotente: pode rodar de novo sem refazer o que já está pronto.
set -euo pipefail
cd "$(dirname "$0")"
source ./vm.env
TG="$HOME/tg"
VM=$(cat NOME_VM 2>/dev/null || hostname)
R="$TG/resultados/$VM"; mkdir -p "$R" "$TG/models"
log() { printf '\033[1;34m[setup]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[erro]\033[0m %s\n' "$*" >&2; exit 1; }
case "$VM" in tg-tdx|tg-audit-tdx) TEE_ESPERADO=tdx;; tg-snp|tg-audit-snp) TEE_ESPERADO=sev-snp;; *) TEE_ESPERADO=none;; esac
LEVE=0; [[ "$VM" == tg-audit-* && -z "${FORCAR_COMPLETO:-}" ]] && LEVE=1

log "1/6 Pacotes do sistema"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  build-essential cmake git curl jq sysstat tmux python3 python3-cryptography tpm2-tools unzip >/dev/null

log "2/6 Conferindo o TEE (esperado: $TEE_ESPERADO)"
CVM=$(systemd-detect-virt --cvm 2>/dev/null || echo none)
MEMENC=$( (sudo journalctl -k -b --no-pager 2>/dev/null; sudo dmesg 2>/dev/null) | grep -m1 -i 'Memory Encryption Features active' || true)
case "$TEE_ESPERADO" in
  tdx)     [[ "$MEMENC" == *TDX* ]] || die "VM TDX sem 'Memory Encryption Features active: Intel TDX' no log do kernel. NÃO meça; avise a equipe." ;;
  sev-snp) [[ "$MEMENC" == *SEV* ]] || die "VM SNP sem 'Memory Encryption Features active: AMD SEV' no log do kernel. NÃO meça; avise a equipe." ;;
  none)    [[ -z "$MEMENC" ]] || die "Baseline com criptografia de memória ativa ($MEMENC): VM errada?" ;;
esac
log "TEE ok: ${MEMENC:-sem criptografia de memória (baseline)}; systemd-detect-virt --cvm: $CVM"

COMMIT="-"; SHA="-"; PSHA="-"
if (( ! LEVE )); then
  log "3/6 llama.cpp $LLAMA_REF"
  [[ -n "$LLAMA_REF" ]] || die "LLAMA_REF vazio no vm.env"
  [[ -d "$TG/llama.cpp" ]] || git clone -q "$LLAMA_REPO" "$TG/llama.cpp"
  cd "$TG/llama.cpp"
  git fetch -q --tags
  git checkout -q "$LLAMA_REF"
  COMMIT=$(git rev-parse HEAD)
  if [[ ! -x build/bin/llama-server || "$(cat build/.tg_commit 2>/dev/null)" != "$COMMIT" ]]; then
    # Mesmo conjunto de instruções em todas as CPUs (Milan não tem AVX-512): AVX2 + FMA + F16C.
    cmake -B build -DCMAKE_BUILD_TYPE=Release -DGGML_NATIVE=OFF \
      -DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON -DGGML_AVX512=OFF \
      -DBUILD_SHARED_LIBS=OFF >/dev/null
    cmake --build build --config Release -j "$(nproc)" --target llama-server >/dev/null
    echo "$COMMIT" > build/.tg_commit
  fi
  cd "$TG"

  log "4/6 Modelo (4,1 GB) e conferência do SHA-256"
  M="$TG/models/$MODEL_FILE"
  if [[ ! -f "$M" ]]; then
    curl -fL --retry 5 -C - -o "$M.part" "$MODEL_URL"
    mv "$M.part" "$M"
  fi
  SHA=$(sha256sum "$M" | cut -d' ' -f1)
  if [[ "$SHA" != "$MODEL_SHA256" ]]; then
    rm -f "$M"; die "SHA-256 do modelo não confere ($SHA); arquivo apagado. Rode o setup de novo."
  fi

  log "5/6 Prompts"
  [[ -f prompts.jsonl ]] || die "falta ~/tg/prompts.jsonl (gerado na Fase 0 por analise/preparar_prompts.py)"
  PSHA=$(sha256sum prompts.jsonl | cut -d' ' -f1)
else
  log "3-5/6 VM do Audit Agent: sem llama.cpp, modelo e prompts (não são usados aqui)"
fi

log "6/6 Registro do ambiente em $R/ambiente.txt"
{
  echo "vm: $VM"; echo "data_utc: $(date -u +%FT%TZ)"
  echo "tee_kernel: ${MEMENC:-nenhum}"; echo "systemd_detect_virt_cvm: $CVM"
  echo "kernel: $(uname -a)"
  echo "llama_cpp: $LLAMA_REF commit=$COMMIT"
  echo "modelo: $MODEL_FILE sha256=$SHA"
  echo "prompts_sha256: $PSHA"
  echo "threads=$THREADS ctx=$CTX parallel=$PARALLEL n_predict=$N_PREDICT"
  echo "--- lscpu"; lscpu
  echo "--- memoria"; free -m
  echo "--- tee"; sudo bash ./verificar-tee-na-vm.sh
} > "$R/ambiente.txt" 2>&1
if (( LEVE )); then log "Pronto (modo leve)."; else log "Pronto. Próximo passo: ./rodar-fase.sh piloto"; fi
