#!/usr/bin/env python3
"""Microbenchmark do Inference Agent: AES-256-GCM sobre os pesos do modelo, em blocos de 256 MB.

Para cada repetição: lê o arquivo do modelo, cifra cada bloco (nonce novo por bloco),
decifra e confere. Grava uma linha por bloco e por operação, mais o total da repetição.
Os buffers são alocados uma vez e reaproveitados, para que o tempo medido seja só o de AES
(em CVM, tocar páginas novas tem custo extra que não é do AES). A repetição 0 é aquecimento:
a análise a descarta.

  python3 bench_aes.py --vm tg-tdx --tee tdx --arquivo ~/tg/models/llama-2-7b.Q4_K_M.gguf --reps 30 --out aes.csv
"""
import argparse
import csv
import os
import time
from datetime import datetime, timezone

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

CAMPOS = ["vm", "tee", "rep", "bloco", "operacao", "bytes", "ms", "mb_por_s", "inicio_utc"]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--vm", default=os.uname().nodename)
    p.add_argument("--tee", default="nenhum")
    p.add_argument("--arquivo", required=True)
    p.add_argument("--bloco-mb", type=int, default=256)
    p.add_argument("--reps", type=int, default=31)
    p.add_argument("--out", default="aes.csv")
    a = p.parse_args()

    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    novo = not os.path.exists(a.out)
    f = open(a.out, "a", newline="", encoding="utf-8")
    w = csv.DictWriter(f, fieldnames=CAMPOS)
    if novo:
        w.writeheader()

    chave = os.urandom(32)
    tam = a.bloco_mb * 1024 * 1024
    total = os.path.getsize(a.arquivo)
    entrada = bytearray(tam)
    cifrado = bytearray(tam + 16)
    decifrado = bytearray(tam + 16)
    for buf in (entrada, cifrado, decifrado):  # toca todas as páginas antes de medir
        buf[::4096] = b"\x01" * len(buf[::4096])
    print(f"[aes] {a.arquivo}: {total / 2**30:.2f} GiB em blocos de {a.bloco_mb} MB, {a.reps} repetições "
          f"(a 0 é aquecimento)", flush=True)

    def linha(rep, bloco, op, n, seg):
        w.writerow({"vm": a.vm, "tee": a.tee, "rep": rep, "bloco": bloco, "operacao": op, "bytes": n,
                    "ms": round(seg * 1000, 3), "mb_por_s": round(n / 2**20 / seg, 2) if seg > 0 else "",
                    "inicio_utc": datetime.now(timezone.utc).isoformat(timespec="milliseconds")})

    for rep in range(a.reps):
        t_rep = {"leitura": 0.0, "cifrar": 0.0, "decifrar": 0.0}
        with open(a.arquivo, "rb", buffering=0) as m:
            b = 0
            while True:
                t0 = time.perf_counter()
                n = m.readinto(entrada)
                t_lei = time.perf_counter() - t0
                if not n:
                    break
                dado = memoryview(entrada)[:n]
                nonce = os.urandom(12)
                t0 = time.perf_counter()
                enc = Cipher(algorithms.AES(chave), modes.GCM(nonce)).encryptor()
                k = enc.update_into(dado, cifrado)
                enc.finalize()
                t_cif = time.perf_counter() - t0
                tag = enc.tag
                t0 = time.perf_counter()
                dec = Cipher(algorithms.AES(chave), modes.GCM(nonce, tag)).decryptor()
                dec.update_into(memoryview(cifrado)[:k], decifrado)
                dec.finalize()  # confere a tag de autenticação
                t_dec = time.perf_counter() - t0
                if memoryview(decifrado)[:n] != dado:
                    raise SystemExit("erro: decifragem não confere")
                for op, sec in (("leitura", t_lei), ("cifrar", t_cif), ("decifrar", t_dec)):
                    linha(rep, b, op, n, sec)
                    t_rep[op] += sec
                b += 1
        for op, sec in t_rep.items():
            linha(rep, "total", op, total, sec)
        # "carga cifrada" = ler + decifrar todos os blocos (o que o Inference Agent faz ao subir)
        linha(rep, "total", "carga_cifrada", total, t_rep["leitura"] + t_rep["decifrar"])
        f.flush()
        print(f"[aes] rep {rep}/{a.reps - 1}: cifrar {total / 2**20 / t_rep['cifrar']:.0f} MB/s, "
              f"decifrar {total / 2**20 / t_rep['decifrar']:.0f} MB/s", flush=True)
    f.close()
    print(f"[aes] concluído: {a.out}")


if __name__ == "__main__":
    main()
