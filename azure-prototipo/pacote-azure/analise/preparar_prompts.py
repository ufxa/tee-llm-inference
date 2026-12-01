#!/usr/bin/env python3
"""Gera o prompts.jsonl fixo do experimento a partir de um dump do ShareGPT (Fase 0, na máquina local).

Pega a primeira fala humana de cada conversa, filtra pelo tamanho e sorteia N prompts com
semente fixa. O mesmo arquivo (mesmo SHA-256) vai para todas as VMs.

  python3 preparar_prompts.py ShareGPT_V3_unfiltered_cleaned_split.json --n 1000 --out ../vm/prompts.jsonl

Sem --url, o tamanho é estimado de forma conservadora (entre 4 e 3 caracteres por token).
Na VM, o carga.py conta os tokens no próprio servidor e descarta os que passarem de 512
(o mesmo subconjunto em todas as VMs). Com --url (llama-server local), a contagem já é exata aqui.
"""
import argparse
import hashlib
import json
import random
import sys
import urllib.request


def n_tokens(url, texto):
    req = urllib.request.Request(url.rstrip("/") + "/tokenize", data=json.dumps({"content": texto}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return len(json.load(r)["tokens"])


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("sharegpt", help="arquivo JSON do ShareGPT (lista de conversas)")
    p.add_argument("--n", type=int, default=1200, help="um pouco acima do necessário: a VM descarta os que passarem de 512 tokens")
    p.add_argument("--min-tokens", type=int, default=50)
    p.add_argument("--max-tokens", type=int, default=512)
    p.add_argument("--semente", type=int, default=42)
    p.add_argument("--url", help="llama-server local para contar tokens exatos (opcional)")
    p.add_argument("--out", default="prompts.jsonl")
    a = p.parse_args()

    dados = json.load(open(a.sharegpt, encoding="utf-8"))
    candidatos = []
    for conv in dados:
        falas = conv.get("conversations") or []
        humano = next((f.get("value", "") for f in falas if f.get("from") in ("human", "user")), "").strip()
        if humano and a.min_tokens * 4 <= len(humano) <= a.max_tokens * 3:
            candidatos.append((str(conv.get("id", len(candidatos))), humano))
    print(f"{len(candidatos)} candidatos após o filtro por caracteres", file=sys.stderr)

    rnd = random.Random(a.semente)
    rnd.shuffle(candidatos)
    escolhidos = []
    for cid, texto in candidatos:
        if a.url:
            nt = n_tokens(a.url, texto)
            if not a.min_tokens <= nt <= a.max_tokens:
                continue
        escolhidos.append({"id": cid, "prompt": texto})
        if len(escolhidos) == a.n:
            break
    if len(escolhidos) < a.n:
        sys.exit(f"só {len(escolhidos)} prompts atendem ao filtro (pedido: {a.n})")

    with open(a.out, "w", encoding="utf-8") as f:
        for e in escolhidos:
            f.write(json.dumps(e, ensure_ascii=False) + "\n")
    sha = hashlib.sha256(open(a.out, "rb").read()).hexdigest()
    print(f"{a.out}: {len(escolhidos)} prompts, semente {a.semente}, sha256 {sha}")


if __name__ == "__main__":
    main()
