#!/usr/bin/env bash
# Atalho para cada fase do roteiro. Rode na VM como twinguard (sem sudo), dentro de tmux:
#   tmux new -s tg   ->   ./rodar-fase.sh piloto | inferencia | atestacao | aes | audit | rtt-servidor | rtt <ip>
set -euo pipefail
cd "$(dirname "$0")"; source ./vm.env
[[ $EUID -ne 0 ]] || { echo "[erro] não rode com sudo: o script chama sudo sozinho quando precisa" >&2; exit 1; }
VM=$(cat NOME_VM 2>/dev/null || hostname)
R="$HOME/tg/resultados/$VM"; mkdir -p "$R"
TEE=$(case "$VM" in tg-tdx|tg-audit-tdx) echo tdx;; tg-snp|tg-audit-snp) echo snp;; tg-sgx) echo sgx;; *) echo nenhum;; esac)
URL="http://127.0.0.1:$PORT"
SAR_PID=""
trap '[[ -n "$SAR_PID" ]] && kill "$SAR_PID" 2>/dev/null || true' EXIT
monitor() { sar -u -r 5 > "$R/sar-$1.txt" 2>&1 & SAR_PID=$!; }
carga() { python3 carga.py --url "$URL" --prompts prompts.jsonl --vm "$VM" --tee "$TEE" --n-predict "$N_PREDICT" \
            --ctx-slot $(( CTX / PARALLEL )) --max-prompt-tokens "$MAX_PROMPT_TOKENS" "$@"; }

case "${1:-}" in
  piloto)
    ./iniciar-servidor.sh; monitor piloto
    carga --n "$N_PILOTO" --concorrencias 1 --warmup 5 --out "$R/piloto.csv"
    python3 carga.py --resumo "$R/piloto.csv" ;;
  inferencia)
    ./iniciar-servidor.sh; monitor inferencia
    carga --n "$N_REQ" --concorrencias "$CONCORRENCIAS" --warmup "$WARMUP" --out "$R/inferencia.csv"
    python3 carga.py --resumo "$R/inferencia.csv" ;;
  atestacao)
    [[ "$TEE" == tdx || "$TEE" == snp ]] || { echo "[erro] atestação só nas CVMs TDX/SNP"; exit 1; }
    [[ -f "$HOME/tg/ATTEST_CMD" ]] || { echo "[erro] rode antes ./instalar-atestacao.sh"; exit 1; }
    sudo python3 atestacao.py --vm "$VM" --tee "$TEE" --n 1000 --cmd-token "$(cat "$HOME/tg/ATTEST_CMD")" --out "$R/atestacao.csv"
    sudo chown -R "$(id -u):$(id -g)" "$R" ;;
  aes)       python3 bench_aes.py --vm "$VM" --tee "$TEE" --arquivo "$HOME/tg/models/$MODEL_FILE" --reps 31 --out "$R/aes.csv" ;;
  audit)     python3 bench_audit.py local --vm "$VM" --tee "$TEE" --n 10000 --out "$R/audit.csv" ;;
  rtt-servidor) python3 bench_audit.py rtt-servidor --porta 9000 ;;
  rtt)       python3 bench_audit.py rtt --host "${2:?informe o IP privado do Audit Agent}" --porta 9000 --vm "$VM" --tee "$TEE" --n 1000 --out "$R/rtt.csv" ;;
  *) echo "uso: $0 piloto|inferencia|atestacao|aes|audit|rtt-servidor|rtt <ip>"; exit 1 ;;
esac
