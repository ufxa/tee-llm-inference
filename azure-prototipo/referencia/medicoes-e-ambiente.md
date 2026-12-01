# Ambiente real e medições já feitas (base para o protótipo)

Fonte: entregas do Cauã de 26/11/2026 e 27/11/2026, conferidas por hash e recalculadas a partir dos CSVs brutos. Os dados brutos **não** estão neste repositório: ficam com os autores e incluem tokens JWT que não devem ser publicados.

## Assinatura, região e VMs (como o Cauã configurou)

- Região: **westus**. A DC8es_v6 não aparece em East US nesta assinatura.
- Endpoint do MAA da região: `sharedwus.wus.attest.azure.net`.
- Nomes das VMs: prefixo `vm-artigo-` no lugar de `tg-`. O Cauã trocou só esse prefixo nos scripts do pacote.

| VM | SKU | Papel | Segurança | Disco |
|---|---|---|---|---|
| vm-artigo-tdx | Standard_DC8es_v6 | TEE TDX (Xeon Platinum 8573C) | ConfidentialVM | NVMe |
| vm-artigo-base-intel | Standard_D8s_v6 | baseline do TDX | TrustedLaunch | NVMe |
| vm-artigo-snp-v6 | Standard_DC8as_v6 | TEE SEV-SNP (EPYC 9V74, Genoa) | ConfidentialVM | SCSI |
| vm-artigo-base-amd | Standard_D8as_v6 | baseline do SNP | TrustedLaunch | NVMe |
| vm-artigo-snp | Standard_DC8as_v5 | SNP da rodada 1 (não usar no protótipo) | ConfidentialVM | SCSI |
| vm-artigo-audit-tdx | Standard_DC2es_v6 | Audit Agent TDX | ConfidentialVM | NVMe |
| vm-artigo-audit-snp | Standard_DC2as_v5 | Audit Agent SNP | ConfidentialVM | SCSI |

- **Cota regional total: 10 vCPUs.** Só cabe uma VM de 8 vCPUs mais uma de 2 ao mesmo tempo, então as campanhas TDX e SNP precisam rodar em sequência.
- Imagens: CVM `Canonical:ubuntu-24_04-lts:cvm:24.04.202610280`; baselines `...:server:24.04.202610250`.
- Kernel: `7.0.0-101x-azure-fde` nas CVMs.
- llama.cpp tag `b12669` (commit `30ec35ae2e27f1eca486af02b9d3d53fa7a26950`).
- Modelo `llama-2-7b.Q4_K_M.gguf`, sha256 `4567208c2221da5a9f2ded6cc26ce58dd47d0410902c3f57a4a3ed104ce51b0b`.
- O guest SNP **não expõe AVX-512** (DC8as_v5). A DC8as_v6 expõe.
- Cliente de atestação: `Azure/cvm-attestation-tools` tag `v1.0.35`, via `sudo attest --c config_<snp|tdx>.json`, que é atestação de plataforma. O token sai na saída de erro (logging), e o `vm/atestacao.py` já trata isso.

## Achado verificado nos tokens reais (base do protocolo do KBS)

`x-ms-runtime.user-data` = **SHA-512 (hex, 128 caracteres) do JSON das user-claims**, exatamente como o cliente o serializa. Exemplo conferido: com `"claims": {"user-claims": {"nonce": "twinguard"}}` no config, `user-data = sha512('{"user-claims": {"nonce": "twinguard"}}')`. A serialização usa espaço depois de `:` e de `,`, como o `json.dumps` padrão do Python. O hash bateu nos tokens de TDX e de SNP.

Campos presentes nos tokens, úteis para a política do KBS:

| Campo | TDX | SNP |
|---|---|---|
| `x-ms-attestation-type` | `tdxvm` | `sevsnpvm` |
| `x-ms-compliance-status` | `azure-compliant-cvm` | `azure-compliant-cvm` |
| Depuração | `tdx_td_attributes_debug` (false) | `x-ms-sevsnpvm-is-debuggable` (false) |
| Medida de lançamento | `tdx_mrtd` | `x-ms-sevsnpvm-launchmeasurement` |
| Outros | `attester_tcb_status` (`UpToDate`) | `x-ms-sevsnpvm-chip-family` (`Genoa`) |

Comuns aos dois:
- `x-ms-runtime.keys`: chave `HCLAkPub`;
- `x-ms-runtime.vm-configuration.secure-boot` e `tpm-enabled`;
- `iss` = `https://sharedwus.wus.attest.azure.net`;
- cabeçalho `jku` = `https://sharedwus.wus.attest.azure.net/certs`;
- `alg` = RS256; o JWKS do MAA traz `x5c` e `kid`.

A atestação de plataforma **não** mede o código do convidado (kernel, binários). Ver o risco R1 do plano.

## Medições (medianas; p95 entre parênteses)

### Inferência

Latência média por requisição em c=1: TDX 16,2 s; SNP v6 19,2 s; baselines de 16 a 18 s. São 128 tokens de saída e prompts do ShareGPT com até 512 tokens.

Overhead pareado do TEE sobre a baseline de mesma CPU:

| Par | c=1 | c=2 | c=4 | Observação |
|---|---|---|---|---|
| TDX | −3,2% | −4,4% | −3,7% | Numa repetição em outra máquina física deu +1,8%: indistinguível de zero |
| SNP v6 | +4,0% | +26,2% | +5,3% | c=2 é anômalo e sem causa conhecida |

### Atestação (1000 repetições, 0 falhas)

| Etapa | TDX | SNP v5 | SNP v6 |
|---|---|---|---|
| `token_maa` | 1.223 ms (1.637) | 1.661 ms (2.086) | 1.654 ms (2.077) |
| Verificação do JWT com chaves em cache | 0,26 ms | 0,35 ms | 0,26 ms |
| Verificação sem cache | 34 ms | 37 ms | — |
| `quote_vtpm` | 16 ms | 37 ms | — |
| `relatorio_hw` (multimodal) | 415 ms (1.205) | 443 ms (1.672) | — |

### Agentes

- Merkle append com raiz: cerca de 5 µs.
- Ed25519 da raiz: 37 a 51 µs.
- RTT entre CVMs na rede privada: 0,19 ms (TDX) e 0,26 ms (SNP).
- AES-256-GCM: TDX e baseline Intel em torno de 5.850 MB/s; SNP v6 9.497 MB/s contra 9.759 na baseline AMD.

## Implicação da política de frescor do artigo

O artigo define AF = e^(−λ·Δt), com λ = 0,01 s⁻¹, e re-atesta quando AF < θ_att = 0,90, ou seja, quando **Δt > ~10,5 s**.

- Na GPU (14 req/s), isso dava cerca de 149 requisições por atestação e o "0,66%" do texto.
- Na CPU (cerca de 16 s por requisição), a mesma política **re-atesta praticamente a cada requisição**. Cada re-atestação custa de 1,2 a 1,7 s, o que dá cerca de 8 a 10% em c=1.

O experimento E3 precisa mostrar isso e testar valores de θ_att e λ. O texto do artigo terá de discutir.
