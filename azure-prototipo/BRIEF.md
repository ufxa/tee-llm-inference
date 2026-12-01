# Tarefa: implementar o protótipo de ponta a ponta do TwinGuard (fase P0) e preparar a entrega para a Azure

## Antes de tudo: branch e pasta

Este repositório é **público** (`ufxa/tee-llm-inference`). O material desta tarefa está na branch **`azure/prototipo-plano`**, na pasta **`azure-prototipo/`**. A sessão na nuvem começa no `main`, então faça primeiro:

```bash
git fetch origin azure/prototipo-plano
git checkout -b azure/prototipo-p0 origin/azure/prototipo-plano
cd azure-prototipo
```

Todos os caminhos abaixo são relativos a `azure-prototipo/`. **Não altere o `main`, nem `paper/`, `src/`, `data/` ou `scripts/` da raiz.** No fim, abra o PR de `azure/prototipo-p0` para **`azure/prototipo-plano`** (não para `main`).

Você vai trabalhar **só neste repositório e sem acesso à Azure**. Quem executa na Azure é o Cauã, a partir do pacote que você entregar. Cada erro que sobrar custa dinheiro real, então a barra de qualidade é: **revisado, testado contra falhas e com teste de fumaça barato antes da campanha**.

Leia primeiro:
1. `plano/plano.tex` (ou o PDF): arquitetura, protocolo, experimentos E0–E4, cronograma, riscos.
2. `referencia/medicoes-e-ambiente.md`: ambiente real (westus, nomes `vm-artigo-*`, cota de 10 vCPUs), achado do `user-data` e números já medidos.
3. `referencia/artigo-trechos-agentes.tex`: como o artigo define CIS, AF, OP, PG, CS, os agentes, o ruído gaussiano nos logits e o mapeamento de controles. **O protótipo deve implementar o que está escrito**, salvo onde o plano (seção 2.2) diz que o Azure não permite.
4. `pacote-azure/`: pacote de medição que já rodou com sucesso na Azure. Reaproveite as convenções (`config.sh`, `check_args`, coleta com hash, desalocação conferida, `tmux`, CSV incremental) e o código (`vm/carga.py`, `vm/atestacao.py` com verificação de JWT, `vm/bench_audit.py` com Merkle RFC 6962).

## O que construir

Coloque tudo em `prototipo/`. Python 3.12 da biblioteca padrão mais `cryptography`, que está no Ubuntu 24.04 como `python3-cryptography`. Evite dependências que exijam pip nas VMs.

1. **KBS (Key Broker Service)** (`prototipo/kbs/`): HTTP na rede privada. Emite nonces de uso único. Recebe o token do MAA e o JSON das user-claims e confere:
   - assinatura RS256 com o JWKS do `jku`, com `jku` restrito a uma lista permitida;
   - `exp` e `nbf`;
   - `x-ms-attestation-type` ∈ {`tdxvm`, `sevsnpvm`};
   - `x-ms-compliance-status` = `azure-compliant-cvm`;
   - depuração desligada;
   - medida de lançamento numa lista permitida (configurável, com mais de um valor);
   - `x-ms-runtime.user-data` = SHA-512 do JSON recebido;
   - nonce emitido por este KBS e ainda não usado.

   Se tudo passar, devolve a chave mestra do modelo cifrada para a chave pública X25519 efêmera presente nas claims (ECIES: X25519 + HKDF-SHA256 + AES-256-GCM). Toda decisão, liberação ou negação com o motivo, vai para o Audit Agent.
2. **Ferramenta de cifragem do modelo** (`prototipo/cifrar_modelo.py`): blocos de 256 MB, AES-256-GCM, chave por bloco $k_c = \mathrm{HKDF}(k_m \| \mathrm{idx} \| \mathrm{nonce})$, como no artigo. Gera um manifesto com hash.
3. **Inference Agent** (`prototipo/ia/`): na subida, gera o par X25519 em memória, pede o nonce, escreve as user-claims (`nonce`, `pk` = hash da chave pública, `tls` = hash do certificado do gateway) no config do `attest`, roda o cliente oficial e pede a chave ao KBS. Depois decifra os blocos **só para a RAM**, sem plaintext em disco (por exemplo `memfd` ou `/dev/shm`, e meça), e sobe o `llama-server` a partir dali.
4. **Patch do llama.cpp** (`prototipo/llama-patch/`): sobre a tag `b12669`, um amostrador que soma $\mathcal{N}(0,\sigma^2 I)$ aos logits antes da amostragem, com $\sigma = \Delta_f\sqrt{2\ln(1{,}25/\delta)}/\epsilon$, e parâmetros por requisição no `/completion`. Com $\epsilon$ ausente ou infinito, o comportamento tem de ser idêntico ao original.
5. **Gateway + Attestation Agent** (`prototipo/gateway/`): HTTPS com chave gerada em memória (o hash do certificado vai nas claims). Cache de atestação pelo AF do artigo, com $\lambda_a$ e $\theta_{\text{att}}$ configuráveis. CIS por requisição (eq. do artigo). Repassa ao `llama-server` local. Envia o evento ao Audit Agent (modo síncrono e modo assíncrono). Devolve a resposta com o recibo de auditoria (índice da folha).
6. **Audit Agent** (`prototipo/auditoria/`): folha $\ell_i = \mathrm{SHA256}(q_i \| t_i \| \mathrm{CIS} \| \mathrm{ctrl\_map})$, Merkle RFC 6962, raiz assinada com Ed25519 a cada N eventos ou T segundos, log em disco só por acréscimo, e ferramenta de verificação (provas de inclusão e consistência).
7. **Cliente** (`prototipo/cliente/`): extensão do `carga.py` que fala HTTPS com o gateway, confere uma vez por sessão o token e a amarração TLS, e mede a latência de ponta a ponta. Precisa suportar as configurações de ablação C0–C4 do plano.

## Testes obrigatórios (rodar aqui, sem Azure)

- Simuladores de MAA e do cliente `attest`: chave RSA de teste, JWKS local e tokens com os mesmos campos dos tokens reais descritos em `referencia/`.
- **S1–S7 do plano**, automatizados. S2 cobre: VM comum (`azurevm`), token expirado, nonce reutilizado, claims adulteradas e medida fora da lista. Todos negados.
- Testes de falha no estilo do pacote atual (KBS fora do ar, Audit Agent fora do ar, disco cheio, chave errada, bloco adulterado), com mensagens claras e sem deixar processo pendurado.
- Se o ambiente permitir rede e compilação: compile o llama.cpp `b12669` com o patch e rode o S7 com um modelo GGUF minúsculo. Se não permitir, diga exatamente o que ficou sem testar.
- Uma **revisão independente**: um subagente recebe o código (não as suas conclusões) e procura bugs que custem dinheiro ou invalidem dados. Corrija o que for confirmado.

## Scripts para o Cauã (Azure)

Em `prototipo/infra/`, no mesmo estilo de `pacote-azure/infra/` (reaproveite o `config.sh` com `LOCATION=westus`, os nomes `vm-artigo-*` e `MAA_HOST=sharedwus.wus.attest.azure.net`):

- **P1 `fumaca-prototipo.sh`**: usa só `vm-artigo-audit-tdx` e `vm-artigo-audit-snp`. Roda S1, S2 e S6 com tokens reais e testa o risco R1 (`--t guest` e PCR 23). Desaloca sempre no final, mesmo com erro, e mostra um resumo OK/FALHOU.
- **P2/P3 `campanha.sh <tdx|snp>`**: E0–E4 na VM grande mais a VM do Audit Agent correspondente. Ajusta e restaura a desalocação automática para um horário logo após o fim previsto. Coleta com hash e desaloca.
- **P4**: negativo com `vm-artigo-base-amd` (S2 com VM comum).
- Respeite a cota regional de 10 vCPUs: TDX e SNP em sequência.

## Entrega

1. `entrega/` com:
   - `LEIA-ME.md`: passo a passo para o Cauã;
   - `docs/roteiro-prototipo.pdf`: fases, comandos, checklists, critérios para seguir de fase;
   - `docs/custos.pdf`: preço por hora de cada VM em westus consultado na API pública Azure Retail Prices, com a data da consulta; horas por fase; total com 30% de margem; o que continua cobrando com as VMs desalocadas (discos e IPs) e como zerar no fim.
2. `scripts/empacotar.sh`: gera `TwinGuard-prototipo-<data>.zip` com `prototipo/`, `entrega/` e o que mais for preciso.
3. Um relatório curto (`entrega/RELATORIO-P0.md`): o que foi implementado, o que foi testado (com saída), o que só a Azure confirma, os riscos que continuam.

Faça commits pequenos na branch `azure/prototipo-p0` e, no fim, abra um PR para `azure/prototipo-plano`. **O repositório é público:** nunca coloque tokens, chaves, JWT, IPs públicos ou dados brutos. Não publique nada fora deste repositório.

## Critério de pronto

- `scripts/empacotar.sh` gera o zip.
- Todos os testes locais passam, e a saída deles está no relatório.
- A revisão independente foi feita e os achados confirmados foram corrigidos.
- `custos.pdf` tem os preços com a data da consulta.
- O PR para `azure/prototipo-plano` está aberto.
