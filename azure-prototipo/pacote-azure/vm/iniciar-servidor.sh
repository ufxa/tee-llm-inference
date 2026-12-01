#!/usr/bin/env bash
# Sobe o llama-server em 127.0.0.1 (nada exposto à rede) e espera ficar pronto.
# A decisão "já está rodando" é feita pelo /health, não por PID antigo.
# Uso: ./iniciar-servidor.sh        |  ./iniciar-servidor.sh parar
set -euo pipefail
cd "$(dirname "$0")"; source ./vm.env
# Só para o teste de fumaça nas VMs pequenas (8 GB): TG_CTX, TG_PARALLEL e TG_THREADS sobrepõem o vm.env.
CTX=${TG_CTX:-$CTX}; PARALLEL=${TG_PARALLEL:-$PARALLEL}; THREADS=${TG_THREADS:-$THREADS}
URL="http://127.0.0.1:$PORT"
if [[ "${1:-}" == "parar" ]]; then
  pkill -f "llama-server .*--port $PORT" && echo "servidor parado" || echo "servidor não estava rodando"; exit 0
fi
if curl -fs "$URL/health" 2>/dev/null | grep -q '"ok"'; then echo "servidor já está rodando e pronto"; exit 0; fi
pgrep -f "llama-server .*--port $PORT" >/dev/null && { echo "[erro] há um llama-server travado; rode: ./iniciar-servidor.sh parar" >&2; exit 1; }
nohup "$HOME/tg/llama.cpp/build/bin/llama-server" \
  -m "$HOME/tg/models/$MODEL_FILE" -t "$THREADS" -c "$CTX" -np "$PARALLEL" \
  --host 127.0.0.1 --port "$PORT" > "$HOME/tg/llama-server.log" 2>&1 &
for _ in $(seq 1 150); do
  if curl -fs "$URL/health" 2>/dev/null | grep -q '"ok"'; then echo "servidor pronto"; exit 0; fi
  sleep 2
done
echo "[erro] servidor não respondeu em 5 min; veja ~/tg/llama-server.log" >&2; exit 1
