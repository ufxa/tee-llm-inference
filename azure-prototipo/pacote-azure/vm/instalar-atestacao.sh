#!/usr/bin/env bash
# Instala o cliente oficial de atestação do Azure (Azure/cvm-attestation-tools, tag fixa) numa Confidential VM
# e gera as configurações apontando para o MAA da região (MAA_HOST no vm.env). Testa uma atestação no final.
# Uso (na CVM): cd ~/tg && ./instalar-atestacao.sh
set -euo pipefail
cd "$(dirname "$0")"; source ./vm.env
TG="$HOME/tg"; TAG="v1.0.35"
VM=$(cat NOME_VM 2>/dev/null || hostname)
case "$VM" in *tdx*) TEE=tdx;; *snp*) TEE=snp;; *) echo "[erro] $VM não é Confidential VM (TDX/SNP)" >&2; exit 1;; esac

if [[ ! -d "$TG/cvm-attestation-tools" ]]; then
  git clone -q --depth 1 --branch "$TAG" https://github.com/Azure/cvm-attestation-tools.git "$TG/cvm-attestation-tools"
fi
if ! command -v attest >/dev/null; then
  (cd "$TG/cvm-attestation-tools/cvm-attestation" && sudo ./install.sh) > "$TG/instalar-atestacao.log" 2>&1 \
    || { echo "[erro] install.sh falhou; veja $TG/instalar-atestacao.log" >&2; exit 1; }
fi
ATTEST=$(command -v attest) || { echo "[erro] comando 'attest' não ficou no PATH após a instalação" >&2; exit 1; }

mkdir -p "$TG/attest-config"
for t in snp tdx; do
  sed -E "s#https://shared[a-z0-9]+\.[a-z0-9]+\.attest\.azure\.net#https://$MAA_HOST#; s#\"nonce\": \"[^\"]*\"#\"nonce\": \"twinguard\"#" \
    "$TG/cvm-attestation-tools/cvm-attestation/config_$t.json" > "$TG/attest-config/config_$t.json"
done
grep -q "$MAA_HOST" "$TG/attest-config/config_$TEE.json" || { echo "[erro] não consegui ajustar o endpoint do MAA" >&2; exit 1; }
echo "$ATTEST --c $TG/attest-config/config_$TEE.json" > "$TG/ATTEST_CMD"

echo "[atestacao] teste: $(cat "$TG/ATTEST_CMD")"
saida=$(cd "$TG/attest-config" && sudo $ATTEST --c "$TG/attest-config/config_$TEE.json" 2>&1 || true)
if python3 -c "import re,sys; sys.exit(0 if re.search(r'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{20,}', sys.stdin.read()) else 1)" <<<"$saida"; then
  echo "[atestacao] OK: token JWT do MAA recebido ($MAA_HOST)"
else
  echo "[erro] o cliente rodou mas não devolveu token. Últimas linhas:" >&2; tail -20 <<<"$saida" >&2; exit 1
fi
