# azure-prototipo: protótipo de ponta a ponta do TwinGuard

Repositório de trabalho do protótipo de ponta a ponta do TwinGuard: KBS, Inference Agent, gateway com atestação, ruído DP nos logits e Audit Agent, para Confidential VMs da Azure (Intel TDX e AMD SEV-SNP).

- `BRIEF.md`: tarefa da fase P0 (implementação e testes locais) e da entrega para a Azure.
- `plano/`: plano do protótipo (PDF e fonte LaTeX).
- `referencia/`: ambiente real, medições já feitas e trechos do artigo que especificam os agentes.
- `pacote-azure/`: pacote de medição que já rodou na Azure (base para os scripts novos).
- `prototipo/`, `entrega/`, `scripts/`: criados na fase P0.

Esta pasta fica na branch `azure/prototipo-plano` do repositório público `ufxa/tee-llm-inference`. Não contém dados brutos, tokens nem chaves; os números em `referencia/` são resultados preliminares, ainda não publicados em artigo.
