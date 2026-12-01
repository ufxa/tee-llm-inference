#!/usr/bin/env bash
# TESTE DE FUMAÇA: valida o fluxo inteiro na Azure gastando centavos, ANTES do piloto.
# Usa só as duas VMs pequenas do Audit Agent (2 vCPU cada; ~US$ 0,20/h juntas), que serão usadas depois.
#  1 criar        2 tee (kernel)     3 enviar scripts   4 setup (checa o TEE de novo)
#  5 atestacao (cliente oficial + token real do MAA)    6 tpm (relatório com nonce + quote do vTPM)
#  7 llama (compila b12669, baixa o modelo, 3 requisições reais; só em tg-audit-tdx; precisa de vm/prompts.jsonl)
#  8 audit (Merkle)  9 rtt (rede privada)  10 coletar  -> e SEMPRE desaloca no final, mesmo com erro.
# Duração: ~40 min. Custo esperado: menos de US$ 0,30.
# Pré-requisitos: ./00-preflight.sh sem pendências e ./01-rede.sh já rodado.
cd "$(dirname "$0")" && source ./config.sh
require_az
VMS_F=(tg-audit-tdx tg-audit-snp)
ETAPAS=(criar tee enviar setup atestacao tpm llama audit rtt coletar)
declare -A RES=()

finalizar() {
  echo
  log "Desalocando as VMs do teste (sempre, mesmo em caso de erro)"
  ./04-desalocar.sh "${VMS_F[@]}" || warn "CONFIRA NO PORTAL se ${VMS_F[*]} foram desalocadas"
  echo; log "RESUMO DO TESTE DE FUMAÇA"
  for k in "${ETAPAS[@]}"; do printf '  %-10s %s\n' "$k" "${RES[$k]:-não rodou}"; done
}
trap finalizar EXIT

etapa() {  # etapa <nome> <obrigatória: 1|0> <comando...>
  local nome=$1 obrig=$2; shift 2
  log ">>> etapa $nome"
  if "$@"; then RES[$nome]="OK"; return 0; fi
  RES[$nome]="FALHOU"
  if (( obrig )); then die "etapa '$nome' falhou; corrija antes do piloto (as VMs serão desalocadas)"; fi
  warn "etapa '$nome' falhou (não bloqueia as demais; precisa ser resolvida antes da fase correspondente)"
}
remoto() { local vm=$1; shift; ssh "${ssh_opts[@]}" "$ADMIN_USER@$(vm_public_ip "$vm")" "$@"; }
em_todas() { local vm; for vm in "${VMS_F[@]}"; do log "$vm: $1"; remoto "$vm" "$1" || return 1; done; }

etapa criar  1 ./02-criar-vm.sh "${VMS_F[@]}"
etapa tee    1 ./06-verificar-tee.sh "${VMS_F[@]}"
etapa enviar 1 ./08-enviar-scripts.sh "${VMS_F[@]}"
etapa setup  1 em_todas "cd ~/tg && ./setup-vm.sh"
etapa atestacao 0 em_todas "cd ~/tg && ./instalar-atestacao.sh"
tpm() {
  local vm
  for vm in "${VMS_F[@]}"; do
    remoto "$vm" "cd ~/tg && sudo python3 atestacao.py --vm $vm --n 5 --etapas relatorio_hw,quote_vtpm,token_maa,verif_sem_cache,verif_com_cache \
      --cmd-token \"\$(cat ~/tg/ATTEST_CMD 2>/dev/null)\" --out ~/tg/resultados/$vm/fumaca-atestacao.csv; \
      sudo chown -R \$(id -u):\$(id -g) ~/tg/resultados; \
      echo '--- etapas com sucesso:'; awk -F, 'NR>1 && \$6==1 {print \$3}' ~/tg/resultados/$vm/fumaca-atestacao.csv | sort | uniq -c; \
      awk -F, 'NR>1 && (\$3==\"relatorio_hw\" || \$3==\"quote_vtpm\") && \$6!=1 {bad=1} END {exit bad}' ~/tg/resultados/$vm/fumaca-atestacao.csv" || return 1
  done
}
etapa tpm 0 tpm
llama() {
  [[ -f ../vm/prompts.jsonl ]] || { warn "sem vm/prompts.jsonl: etapa llama pulada (rode de novo depois da Fase 0)"; return 1; }
  remoto tg-audit-tdx "cd ~/tg && FORCAR_COMPLETO=1 ./setup-vm.sh && TG_CTX=2048 TG_PARALLEL=2 TG_THREADS=2 ./iniciar-servidor.sh \
    && python3 carga.py --vm tg-audit-tdx --tee tdx --n 3 --concorrencias 1,2 --warmup 1 --n-predict 16 \
         --ctx-slot 1024 --max-prompt-tokens 512 --out ~/tg/resultados/tg-audit-tdx/fumaca-carga.csv \
    && python3 carga.py --resumo ~/tg/resultados/tg-audit-tdx/fumaca-carga.csv; rc=\$?; ./iniciar-servidor.sh parar; exit \$rc"
}
etapa llama 0 llama
etapa audit 1 em_todas "cd ~/tg && python3 bench_audit.py local --vm \$(cat ~/tg/NOME_VM) --n 500 --provas 50 --out ~/tg/resultados/\$(cat ~/tg/NOME_VM)/fumaca-audit.csv"
rtt() {
  local ip_priv rc
  ip_priv=$(az vm show -d -g "$RG" -n tg-audit-snp --query privateIps -o tsv)
  remoto tg-audit-snp "cd ~/tg && (nohup python3 bench_audit.py rtt-servidor --porta 9000 >/dev/null 2>&1 &) && sleep 2"
  remoto tg-audit-tdx "cd ~/tg && python3 bench_audit.py rtt --host $ip_priv --porta 9000 --vm tg-audit-tdx --n 50 --out ~/tg/resultados/tg-audit-tdx/fumaca-rtt.csv"
  rc=$?
  remoto tg-audit-snp "pkill -f 'bench_audit.py rtt-servidor'" || true
  return $rc
}
etapa rtt 1 rtt
etapa coletar 1 ./09-coletar.sh "${VMS_F[@]}"
for vm in "${VMS_F[@]}"; do echo "--- resultados/$vm"; ls "$RESULTS_DIR/$vm"; done
falhou=0; for k in "${ETAPAS[@]}"; do [[ "${RES[$k]:-}" == OK ]] || falhou=1; done
if (( falhou )); then
  warn "Teste de fumaça terminou com pendências (veja o resumo). Resolva antes da fase que depende delas."
  exit 1
fi
log "Teste de fumaça 100% OK. Pode seguir para o piloto."
