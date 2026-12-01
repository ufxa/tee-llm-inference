# TwinGuard: pacote do experimento de TEE na Azure

Este pacote tem tudo para medir, em VMs confidenciais da Azure, o overhead real de TEE (Intel TDX, AMD SEV-SNP e, opcionalmente, Intel SGX) na inferência de LLM em CPU, além do custo da atestação e dos agentes do TwinGuard.

## O que tem em cada pasta

| Pasta | Quem usa | Conteúdo |
|---|---|---|
| `docs/` | todos | **Roteiro do experimento** (comece por ele), especificação das VMs e custos; fontes LaTeX em `docs/fonte/` |
| `infra/` | **Cauã** (máquina local, Azure CLI) | Criar, ligar, desalocar, verificar, enviar scripts, coletar resultados e apagar as VMs |
| `vm/` | quem mede (dentro das VMs) | Setup padronizado, gerador de carga, atestação e benchmarks dos agentes |
| `analise/` | quem analisa (máquina local) | Gera o arquivo fixo de prompts (Fase 0) e analisa os resultados (Fase 5) |
| `resultados/` | criada pelos scripts | Um subdiretório por VM, preenchido por `infra/06` e `infra/09` |

## Caminho resumido

**Fase 0 (sem custo):**
1. Preencher as linhas `AJUSTE` em `infra/config.sh`.
2. Gerar `vm/prompts.jsonl` com `analise/preparar_prompts.py`.
3. Pedir a cota de vCPU (por família **e** "Total Regional vCPUs").
4. Criar o alerta de orçamento de US$ 50.

**Teste de fumaça, obrigatório antes do piloto.** Custa menos de US$ 0,30 e leva cerca de 40 min:

```bash
cd infra
./00-preflight.sh
./01-rede.sh
./teste-fumaca.sh
```

O teste cria as duas VMs pequenas do Audit Agent e valida tudo na Azure real: criação, TEE, envio, setup, cliente de atestação com token real do MAA, TPM, compilação do llama.cpp, requisições reais, Merkle, RTT e coleta. Depois desaloca as VMs, **mesmo que alguma etapa falhe**, e mostra um resumo com OK ou FALHOU por etapa. Só siga para o piloto com tudo OK.

**Piloto e medição:**

```bash
./02-criar-vm.sh piloto
./08-enviar-scripts.sh piloto
```

**Em cada VM** (via SSH, dentro do `tmux`, sem `sudo`):

```bash
cd ~/tg
./setup-vm.sh
./rodar-fase.sh piloto      # depois: inferencia | atestacao | aes | audit | rtt
```

**Fim de toda sessão.** Os dois comandos precisam terminar sem erro:

```bash
./09-coletar.sh <vms>
./04-desalocar.sh <vms>
```

**Análise:**

```bash
cd analise
python3 analise.py --resultados ../resultados
```

O passo a passo completo está em `docs/TwinGuard-roteiro-experimento.pdf`.

## VMs (região East US)

| VM | SKU | Papel |
|---|---|---|
| tg-tdx / tg-base-intel | DC8es_v6 / D8s_v6 | TDX e baseline, mesma CPU (Emerald Rapids) |
| tg-snp / tg-base-amd | DC8as_v5 / D8as_v5 | SEV-SNP e baseline, mesma CPU (Milan) |
| tg-audit-tdx / tg-audit-snp | DC2es_v6 / DC2as_v5 | Audit Agent em CVM separada |
| tg-sgx / tg-base-sgx | DC8s_v3 / D8s_v5 | SGX e baseline (Ice Lake), em Standard. **Opcional, Fase 6** |

**Custo estimado (API de preços da Azure, 23/11/2026):**
- 6 VMs principais: cerca de **US$ 34 (R$ 196)**, ou até US$ 44 com 30% de margem.
- SGX opcional: cerca de **US$ 20 a mais**.
- O `docs/TwinGuard-custo-testes-TEE.pdf` traz os valores do plano anterior (v5 em East US 2, com o SGX incluso).

## Revisão e testes (24/11/2026)

O pacote passou por uma revisão independente em duas frentes: (1) infraestrutura e flags do `az` e (2) scripts de medição, llama.cpp e atestação. As flags foram conferidas na documentação oficial. Todos os problemas encontrados foram corrigidos e retestados:

| Área | Correção principal | Como foi testado |
|---|---|---|
| Desalocação | Não para no meio da lista e confere que cada VM desalocou | `az` simulado com VM inexistente e com falha na listagem |
| Criação | Se falhar, apaga VM, placa de rede, IP e disco; imagem e controlador de disco escolhidos de forma determinística; SGX em Standard | `az` simulado com falha |
| Coleta | Caminho certo (`resultados/<vm>/`); falha de SSH não é confundida com "sem dados" | `ssh`/`scp` simulados |
| Carga | Erro do servidor, conexão cortada e truncamento contam como erro (antes viravam sucesso); concorrência constante até o fim; prompts grandes demais são descartados igualmente em todas as VMs | Servidor simulado com os 3 tipos de falha: todas registradas como erro, nenhuma como sucesso; pico de concorrência igual a c |
| Versões | llama.cpp na tag `b12669`; SHA-256 do modelo fixado (conferido no Hugging Face) | — |
| Atestação | Cliente oficial `cvm-attestation-tools v1.0.35`, com MAA da região; relatório com nonce novo; timeout de 120 s | Verificação de token válido e adulterado; timeout |
| AES | Buffers reaproveitados; repetição 0 descartada | Arquivo de 60 MB |
| Análise | Acha os CSVs; refeitas não contam como erro; vazão pela lei de Little; para se não houver dados | Dados simulados com overhead conhecido |

**Só a Azure real confirma**, e é isso que o teste de fumaça faz: a capacidade da região, as cotas, a imagem CVM com NVMe, o funcionamento do cliente de atestação no TDX e no SNP, a compilação na VM e a cópia por SSH.

## Pendências antes da Fase 1

- [ ] Decisões em aberto: quem mede, quem analisa, se o SGX entra e o prazo (roteiro, seção 1)
- [ ] `vm/prompts.jsonl`: gerar a partir do ShareGPT, com `analise/preparar_prompts.py`
- [ ] Rodar o `infra/teste-fumaca.sh` e obter tudo OK
- [ ] Cota de vCPU em East US e alerta de orçamento de US$ 50
