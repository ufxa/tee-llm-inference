#!/usr/bin/env python3
"""Microbenchmarks do Audit Agent do TwinGuard.

Modo local (roda na CVM do Audit Agent):
  append de folha numa árvore de Merkle (RFC 6962/9162, SHA-256) com raiz atualizada,
  assinatura Ed25519 da raiz, geração e verificação de prova de inclusão.
    python3 bench_audit.py local --vm tg-audit-tdx --tee tdx --n 10000 --out audit.csv

Modo RTT (latência de rede entre a CVM de inferência e a do Audit Agent, pela rede privada):
  na CVM do Audit Agent:   python3 bench_audit.py rtt-servidor --porta 9000
  na CVM de inferência:    python3 bench_audit.py rtt --host 10.20.1.X --porta 9000 --n 1000 --out rtt.csv
O registro enviado tem o tamanho de uma entrada de auditoria (--bytes, padrão 512).
"""
import argparse
import csv
import hashlib
import os
import random
import socket
import struct
import sys
import time
from datetime import datetime, timezone
from functools import lru_cache


def agora():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def h_folha(d):
    return hashlib.sha256(b"\x00" + d).digest()


def h_no(e, d):
    return hashlib.sha256(b"\x01" + e + d).digest()


class Merkle:
    """Árvore de Merkle append-only. Raiz em O(log n) por append via fronteira (subárvores perfeitas)."""

    def __init__(self):
        self.folhas = []
        self.fronteira = []  # lista de (tamanho, hash), tamanhos decrescentes (potências de 2)

    def append(self, dado):
        hf = h_folha(dado)
        self.folhas.append(hf)
        no = (1, hf)
        while self.fronteira and self.fronteira[-1][0] == no[0]:
            tam, esq = self.fronteira.pop()
            no = (tam * 2, h_no(esq, no[1]))
        self.fronteira.append(no)
        return self.raiz()

    def raiz(self):
        acc = None
        for _, hsh in reversed(self.fronteira):
            acc = hsh if acc is None else h_no(hsh, acc)
        return acc

    def preparar_provas(self):
        folhas = self.folhas

        @lru_cache(maxsize=None)
        def mth(ini, n):
            if n == 1:
                return folhas[ini]
            k = 1 << ((n - 1).bit_length() - 1)
            return h_no(mth(ini, k), mth(ini + k, n - k))

        self._mth = mth

    def prova(self, m, n=None):
        """Caminho de auditoria (RFC 6962, PATH(m, D[n]))."""
        n = len(self.folhas) if n is None else n
        caminho = []

        def path(m, ini, n):
            if n == 1:
                return
            k = 1 << ((n - 1).bit_length() - 1)
            if m < k:
                path(m, ini, k)
                caminho.append(self._mth(ini + k, n - k))
            else:
                path(m - k, ini + k, n - k)
                caminho.append(self._mth(ini, k))

        path(m, 0, n)
        return caminho


def verificar_prova(indice, tamanho, hf, caminho, raiz):
    """Verificação de prova de inclusão (RFC 9162, seção 2.1.3.2)."""
    if indice >= tamanho:
        return False
    fn, sn, r = indice, tamanho - 1, hf
    for p in caminho:
        if sn == 0:
            return False
        if fn & 1 or fn == sn:
            r = h_no(p, r)
            if not fn & 1:
                while True:
                    fn >>= 1
                    sn >>= 1
                    if fn & 1 or fn == 0:
                        break
        else:
            r = h_no(r, p)
        fn >>= 1
        sn >>= 1
    return sn == 0 and r == raiz


def modo_local(a):
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

    campos = ["vm", "tee", "operacao", "rep", "tamanho_arvore", "ms", "ok", "inicio_utc"]
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    novo = not os.path.exists(a.out)
    f = open(a.out, "a", newline="", encoding="utf-8")
    w = csv.DictWriter(f, fieldnames=campos)
    if novo:
        w.writeheader()

    def g(op, rep, tam, seg, ok=True):
        w.writerow({"vm": a.vm, "tee": a.tee, "operacao": op, "rep": rep, "tamanho_arvore": tam,
                    "ms": round(seg * 1000, 5), "ok": int(ok), "inicio_utc": agora()})

    sk = Ed25519PrivateKey.generate()
    pk = sk.public_key()
    arv = Merkle()
    rnd = random.Random(42)
    print(f"[audit] append + raiz + assinatura: {a.n} entradas de {a.bytes} bytes", flush=True)
    raiz = None
    for i in range(a.n):
        entrada = rnd.randbytes(a.bytes)
        t0 = time.perf_counter()
        raiz = arv.append(entrada)
        t1 = time.perf_counter()
        assin = sk.sign(raiz + struct.pack(">Q", i + 1))
        t2 = time.perf_counter()
        g("append_raiz", i, i + 1, t1 - t0)
        g("assinar_raiz", i, i + 1, t2 - t1)
        if i % a.verif_a_cada == 0:
            t3 = time.perf_counter()
            pk.verify(assin, raiz + struct.pack(">Q", i + 1))
            g("verificar_assinatura", i, i + 1, time.perf_counter() - t3)

    print(f"[audit] provas de inclusão: {a.provas} folhas sorteadas", flush=True)
    arv.preparar_provas()
    t0 = time.perf_counter()
    arv._mth(0, a.n)  # pré-computa os hashes internos (custo único)
    g("indexar_arvore", 0, a.n, time.perf_counter() - t0)
    falhas = 0
    for r in range(a.provas):
        m = rnd.randrange(a.n)
        t0 = time.perf_counter()
        cam = arv.prova(m)
        t1 = time.perf_counter()
        ok = verificar_prova(m, a.n, arv.folhas[m], cam, raiz)
        t2 = time.perf_counter()
        falhas += not ok
        g("gerar_prova", r, a.n, t1 - t0)
        g("verificar_prova", r, a.n, t2 - t1, ok)
    f.close()
    if falhas:
        sys.exit(f"[audit] ERRO: {falhas} provas não verificaram")
    print(f"[audit] concluído: {a.out}")


def modo_rtt_servidor(a):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", a.porta))
    s.listen(4)
    print(f"[rtt] servidor de eco na porta {a.porta} (Ctrl+C para parar)", flush=True)
    while True:
        c, end = s.accept()
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        print(f"[rtt] conexão de {end[0]}", flush=True)
        with c:
            while True:
                try:
                    cab = recv_exato(c, 4)
                    dado = recv_exato(c, struct.unpack(">I", cab)[0])
                except ConnectionError:
                    break
                c.sendall(struct.pack(">I", 32) + hashlib.sha256(dado).digest())  # "recibo" do Audit Agent


def recv_exato(s, n):
    partes, falta = [], n
    while falta:
        p = s.recv(falta)
        if not p:
            raise ConnectionError("conexão fechada pelo servidor")
        partes.append(p)
        falta -= len(p)
    return b"".join(partes)


def modo_rtt(a):
    campos = ["vm", "tee", "destino", "rep", "bytes", "ms", "inicio_utc"]
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    novo = not os.path.exists(a.out)
    f = open(a.out, "a", newline="", encoding="utf-8")
    w = csv.DictWriter(f, fieldnames=campos)
    if novo:
        w.writeheader()
    s = socket.create_connection((a.host, a.porta), timeout=10)
    s.settimeout(30)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    carga = os.urandom(a.bytes)
    for i in range(a.n + 20):
        t0 = time.perf_counter()
        s.sendall(struct.pack(">I", len(carga)) + carga)
        n = struct.unpack(">I", recv_exato(s, 4))[0]
        recv_exato(s, n)
        ms = (time.perf_counter() - t0) * 1000
        if i >= 20:  # 20 primeiras = aquecimento
            w.writerow({"vm": a.vm, "tee": a.tee, "destino": a.host, "rep": i - 20, "bytes": a.bytes,
                        "ms": round(ms, 4), "inicio_utc": agora()})
    s.close()
    f.close()
    print(f"[rtt] concluído: {a.out}")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="modo", required=True)
    l = sub.add_parser("local")
    l.add_argument("--vm", default=os.uname().nodename)
    l.add_argument("--tee", default="nenhum")
    l.add_argument("--n", type=int, default=10000)
    l.add_argument("--bytes", type=int, default=512)
    l.add_argument("--provas", type=int, default=1000)
    l.add_argument("--verif-a-cada", type=int, default=10)
    l.add_argument("--out", default="audit.csv")
    s = sub.add_parser("rtt-servidor")
    s.add_argument("--porta", type=int, default=9000)
    r = sub.add_parser("rtt")
    r.add_argument("--host", required=True)
    r.add_argument("--porta", type=int, default=9000)
    r.add_argument("--vm", default=os.uname().nodename)
    r.add_argument("--tee", default="nenhum")
    r.add_argument("--n", type=int, default=1000)
    r.add_argument("--bytes", type=int, default=512)
    r.add_argument("--out", default="rtt.csv")
    a = p.parse_args()
    {"local": modo_local, "rtt-servidor": modo_rtt_servidor, "rtt": modo_rtt}[a.modo](a)


if __name__ == "__main__":
    main()
