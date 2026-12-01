#!/usr/bin/env python3
"""Mede o custo da atestação numa Confidential VM do Azure (TDX ou SEV-SNP).

No Azure, a evidência de hardware chega ao convidado através do paravisor e do vTPM:
  etapa relatorio_hw    : grava um nonce novo no NV index 0x01400002 (user data) e lê o HCL report
                          regenerado em 0x01400001 (relatório TDX/SNP do hardware com o nonce)
  etapa quote_vtpm      : quote do vTPM assinado pela AK (handle 0x81000003), com nonce novo
  etapa token_maa       : evidência -> Microsoft Azure Attestation -> token JWT (ida e volta completa)
  etapa verif_sem_cache : baixa as chaves do MAA (JWKS) e verifica a assinatura e a validade do token
  etapa verif_com_cache : verifica o token com as chaves já em memória (caminho rápido)

Rodar como root (acesso ao TPM):
  sudo python3 atestacao.py --vm tg-tdx --tee tdx --n 1000 --out atestacao.csv

A etapa token_maa chama um cliente de atestação externo (--cmd-token). Use o do repositório
Azure/cvm-attestation-tools, instalado por instalar-atestacao.sh (rodar-fase.sh já passa o comando
certo). O token é procurado na saída padrão e na saída de erro do cliente.
"""
import argparse
import base64
import csv
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from datetime import datetime, timezone

CAMPOS = ["vm", "tee", "etapa", "rep", "ms", "ok", "inicio_utc", "detalhe"]
NV_HCL = "0x01400001"
NV_USERDATA = "0x01400002"
TIMEOUT_S = 120
AK_HANDLE = "0x81000003"


def agora():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def b64url(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def executar(cmd, entrada=None):
    """Roda um comando com timeout. Devolve (ms, ok, saída padrão + saída de erro)."""
    t0 = time.perf_counter()
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=TIMEOUT_S, input=entrada)
        ok, saida = p.returncode == 0, (p.stdout or "") + "\n" + (p.stderr or "")
    except subprocess.TimeoutExpired:
        ok, saida = False, f"timeout de {TIMEOUT_S} s"
    except FileNotFoundError as e:
        ok, saida = False, str(e)
    return (time.perf_counter() - t0) * 1000, ok, saida


def preparar_userdata():
    """Garante que o NV index de user data (0x01400002, 64 bytes) existe."""
    if subprocess.run(["tpm2_nvreadpublic", NV_USERDATA], capture_output=True).returncode == 0:
        return True, ""
    p = subprocess.run(["tpm2_nvdefine", "-C", "o", "-s", "64", "-a", "ownerread|ownerwrite", NV_USERDATA],
                       capture_output=True, text=True)
    return p.returncode == 0, p.stderr


def etapa_relatorio(tmp):
    """Nonce novo em 0x01400002 + leitura do HCL report em 0x01400001 (tempo das duas operações)."""
    nonce = os.path.join(tmp, "nonce.bin")
    with open(nonce, "wb") as f:
        f.write(os.urandom(64))
    t0 = time.perf_counter()
    ms1, ok1, s1 = executar(["tpm2_nvwrite", "-C", "o", NV_USERDATA, "-i", nonce])
    if not ok1:
        return (time.perf_counter() - t0) * 1000, False, "nvwrite: " + s1
    ms2, ok2, s2 = executar(["tpm2_nvread", "-C", "o", NV_HCL, "-o", os.path.join(tmp, "hcl.bin")])
    return (time.perf_counter() - t0) * 1000, ok2, "" if ok2 else "nvread: " + s2


def etapa_quote(tmp):
    nonce = os.urandom(16).hex()
    return executar(["tpm2_quote", "-c", AK_HANDLE, "-l", "sha256:0,1,2,3,4,5,6,7", "-q", nonce,
                     "-m", os.path.join(tmp, "msg"), "-s", os.path.join(tmp, "sig"),
                     "-o", os.path.join(tmp, "pcrs"), "-g", "sha256"])


def extrair_jwt(saida):
    """Acha o maior JWT (eyJ....eyJ....assinatura) em qualquer lugar da saída do cliente."""
    achados = re.findall(r"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{20,}", saida or "")
    return max(achados, key=len) if achados else None


def baixar_jwks(url):
    with urllib.request.urlopen(url, timeout=30) as r:
        return json.load(r)


def verificar_jwt(token, jwks):
    """Verifica a assinatura RS256 do token com o certificado x5c do JWKS e a validade (exp)."""
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import padding

    cab_b64, corpo_b64, sig_b64 = token.split(".")
    cab = json.loads(b64url(cab_b64))
    corpo = json.loads(b64url(corpo_b64))
    chave = next((k for k in jwks.get("keys", []) if k.get("kid") == cab.get("kid")), None)
    if chave is None:
        raise ValueError(f"kid {cab.get('kid')} não está no JWKS")
    cert = x509.load_der_x509_certificate(base64.b64decode(chave["x5c"][0]))
    cert.public_key().verify(b64url(sig_b64), f"{cab_b64}.{corpo_b64}".encode(),
                             padding.PKCS1v15(), hashes.SHA256())
    if corpo.get("exp") and corpo["exp"] < time.time():
        raise ValueError("token expirado")
    return corpo


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--vm", default=os.uname().nodename)
    p.add_argument("--tee", default="nenhum")
    p.add_argument("--n", type=int, default=1000)
    p.add_argument("--out", default="atestacao.csv")
    p.add_argument("--etapas", default="relatorio_hw,quote_vtpm,token_maa,verif_sem_cache,verif_com_cache")
    p.add_argument("--cmd-token", default="",
                   help="comando (caminho absoluto) que imprime um token JWT do MAA; vazio = pula token_maa")
    p.add_argument("--token-arquivo", help="usa um token já salvo (para testar a verificação)")
    p.add_argument("--jwks-arquivo", help="usa um JWKS local em vez de baixar (para testes)")
    p.add_argument("--intervalo-ms", type=float, default=0, help="pausa entre repetições do token_maa")
    a = p.parse_args()

    etapas = a.etapas.split(",")
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    novo = not os.path.exists(a.out)
    f = open(a.out, "a", newline="", encoding="utf-8")
    w = csv.DictWriter(f, fieldnames=CAMPOS)
    if novo:
        w.writeheader()

    def gravar(etapa, rep, ms, ok, detalhe=""):
        w.writerow({"vm": a.vm, "tee": a.tee, "etapa": etapa, "rep": rep, "ms": round(ms, 4),
                    "ok": int(ok), "inicio_utc": agora(), "detalhe": " ".join(str(detalhe).split())[:200]})
        f.flush()

    tmp = tempfile.mkdtemp(prefix="tg-att-")
    falhas = {}

    def repetir(nome, fn):
        if nome not in etapas:
            return
        print(f"[atestacao] {nome}: {a.n} repetições", flush=True)
        for i in range(a.n):
            ms, ok, det = fn()
            gravar(nome, i, ms, ok, "" if ok else det)
            if not ok:
                falhas[nome] = falhas.get(nome, 0) + 1
                if falhas[nome] >= 5 and i < 10:
                    print(f"[atestacao] {nome} falhando desde o início; pulando. Último erro: {det[:300]}", flush=True)
                    return
        f.flush()

    if shutil.which("tpm2_nvread"):
        if "relatorio_hw" in etapas:
            ok, err = preparar_userdata()
            if ok:
                repetir("relatorio_hw", lambda: etapa_relatorio(tmp))
            else:
                print(f"[atestacao] não consegui criar o NV index {NV_USERDATA}: {err.strip()}; pulando relatorio_hw")
        repetir("quote_vtpm", lambda: etapa_quote(tmp))
    else:
        print("[atestacao] tpm2-tools ausente; pulando hcl_report e quote_vtpm (sudo apt install tpm2-tools)")

    token = None
    if a.token_arquivo:
        token = open(a.token_arquivo).read().strip()
    if "token_maa" in etapas and not a.token_arquivo:
        cmd = shlex.split(a.cmd_token) if a.cmd_token else [""]
        if not cmd[0] or not shutil.which(cmd[0]):
            print(f"[atestacao] '{cmd[0]}' não encontrado; pulando token_maa. Rode ./instalar-atestacao.sh.")
        else:
            def fn():
                ms, ok, out = executar(cmd)
                nonlocal token
                t = extrair_jwt(out) if ok else None
                if t:
                    token = t
                if a.intervalo_ms:
                    time.sleep(a.intervalo_ms / 1000)
                return ms, bool(t), "" if t else out
            repetir("token_maa", fn)

    if token:
        with open(os.path.join(os.path.dirname(os.path.abspath(a.out)), f"token-exemplo-{a.vm}.jwt"), "w") as tf:
            tf.write(token)
        cab = json.loads(b64url(token.split(".")[0]))
        jku = cab.get("jku")

        def obter_jwks():
            if a.jwks_arquivo:
                return json.load(open(a.jwks_arquivo))
            if not jku:
                raise ValueError("token sem 'jku' no cabeçalho")
            return baixar_jwks(jku)

        def verif(cache):
            t0 = time.perf_counter()
            try:
                jw = cache if cache is not None else obter_jwks()
                verificar_jwt(token, jw)
                return (time.perf_counter() - t0) * 1000, True, ""
            except Exception as e:
                return (time.perf_counter() - t0) * 1000, False, f"{type(e).__name__}: {e}"

        repetir("verif_sem_cache", lambda: verif(None))
        try:
            jwks_cache = obter_jwks()
            repetir("verif_com_cache", lambda: verif(jwks_cache))
        except Exception as e:
            print(f"[atestacao] não consegui obter o JWKS: {e}")
    elif any(e in etapas for e in ("verif_sem_cache", "verif_com_cache")):
        print("[atestacao] sem token; pulando as etapas de verificação")

    f.close()
    shutil.rmtree(tmp, ignore_errors=True)
    print(f"[atestacao] concluído: {a.out}" + (f"  falhas: {falhas}" if falhas else ""))


if __name__ == "__main__":
    sys.exit(main())
