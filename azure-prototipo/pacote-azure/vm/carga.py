#!/usr/bin/env python3
"""Gerador de carga do TwinGuard para o llama-server (llama.cpp).

Roda DENTRO da VM, contra 127.0.0.1, para que a rede não entre na medida.
Usa só a biblioteca padrão do Python. Grava uma linha de CSV por requisição,
assim que ela termina; se a VM cair, rodar de novo retoma de onde parou.

Exemplos:
  python3 carga.py --url http://127.0.0.1:8080 --prompts prompts.jsonl \
      --vm tg-tdx --tee tdx --n 1000 --concorrencias 1,2,4 --out inferencia.csv
  python3 carga.py --resumo inferencia.csv
"""
import argparse
import csv
import http.client
import json
import os
import statistics
import sys
import threading
import time
from datetime import datetime, timezone
from urllib.parse import urlparse

CAMPOS = ["vm", "tee", "concorrencia", "req_id", "prompt_id", "tokens_entrada", "tokens_saida",
          "ttft_ms", "latencia_ms", "tokens_por_s", "tokens_por_s_e2e", "inicio_utc", "fim_utc", "erro"]
# tokens_por_s     = velocidade de geração (decode) reportada pelo servidor (timings.predicted_per_second)
# tokens_por_s_e2e = tokens gerados / latência total (inclui fila e prefill)
VAZIO = {k: "" for k in ("tokens_entrada", "tokens_saida", "ttft_ms", "latencia_ms", "tokens_por_s", "tokens_por_s_e2e")}


def agora():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def carregar_prompts(caminho):
    prompts = []
    with open(caminho, encoding="utf-8") as f:
        for linha in f:
            if linha.strip():
                d = json.loads(linha)
                prompts.append((str(d["id"]), d["prompt"]))
    if not prompts:
        sys.exit(f"nenhum prompt em {caminho}")
    return prompts


class FalhaRequisicao(Exception):
    pass


def requisicao(url, prompt, n_predict, timeout=900):
    """Envia uma requisição /completion com streaming e mede TTFT e latência.

    Levanta FalhaRequisicao se o servidor mandar erro, se o stream terminar sem o evento final,
    ou se a geração não tiver exatamente n_predict tokens (contexto estourado, truncamento).
    """
    u = urlparse(url)
    corpo = json.dumps({
        "prompt": prompt, "n_predict": n_predict, "temperature": 0, "seed": 42,
        "ignore_eos": True, "cache_prompt": False, "stream": True,
    })
    conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=timeout)
    t0 = time.perf_counter()
    ttft = None
    final = None
    try:
        conn.request("POST", "/completion", body=corpo, headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
        if resp.status != 200:
            raise FalhaRequisicao(f"HTTP {resp.status}: {resp.read(300)!r}")
        while True:
            linha = resp.readline()
            if not linha:
                break
            linha = linha.strip()
            if not linha.startswith(b"data:"):
                continue
            d = json.loads(linha[5:])
            if "error" in d:
                raise FalhaRequisicao(f"erro do servidor: {json.dumps(d['error'])[:200]}")
            if d.get("content") and ttft is None:
                ttft = time.perf_counter() - t0
            if d.get("stop"):
                final = d
                break
    finally:
        conn.close()
    lat = time.perf_counter() - t0
    if final is None:
        raise FalhaRequisicao("stream terminou sem o evento final (conexão caiu?)")
    tim = final.get("timings") or {}
    saida = tim.get("predicted_n", final.get("tokens_predicted"))
    if final.get("truncated"):
        raise FalhaRequisicao("resposta truncada (contexto insuficiente)")
    if saida != n_predict:
        raise FalhaRequisicao(f"gerou {saida} tokens, esperado {n_predict}")
    if ttft is None:
        raise FalhaRequisicao("nenhum token recebido")
    return {
        "tokens_entrada": tim.get("prompt_n", final.get("tokens_evaluated", "")),
        "tokens_saida": saida,
        "ttft_ms": round(ttft * 1000, 3),
        "latencia_ms": round(lat * 1000, 3),
        "tokens_por_s": round(tim["predicted_per_second"], 4) if tim.get("predicted_per_second") else "",
        "tokens_por_s_e2e": round(saida / lat, 4),
    }


def saude(url):
    u = urlparse(url)
    try:
        c = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=10)
        c.request("GET", "/health")
        r = c.getresponse()
        ok = r.status == 200 and b"ok" in r.read()
        c.close()
        return ok
    except OSError:
        return False


def filtrar_prompts(url, prompts, max_tokens, ctx_slot, n_predict, saida_ids):
    """Conta os tokens de cada prompt no próprio servidor e descarta os que passam do limite.

    O tokenizador é o mesmo em todas as VMs, então o subconjunto mantido é idêntico em todas
    (a lista de ids fica em saida_ids para conferência)."""
    u = urlparse(url)
    mantidos, maior = [], 0
    for pid, texto in prompts:
        c = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=60)
        c.request("POST", "/tokenize", body=json.dumps({"content": texto}), headers={"Content-Type": "application/json"})
        n = len(json.loads(c.getresponse().read())["tokens"])
        c.close()
        if n <= max_tokens and n + n_predict + 8 <= ctx_slot:
            mantidos.append((pid, texto))
            maior = max(maior, n)
    with open(saida_ids, "w", encoding="utf-8") as f:
        f.write("\n".join(pid for pid, _ in mantidos) + "\n")
    print(f"[carga] prompts: {len(mantidos)} de {len(prompts)} cabem (até {max_tokens} tokens; maior mantido = {maior})")
    if len(mantidos) < 100:
        sys.exit("[carga] ERRO: menos de 100 prompts cabem no limite; regere o prompts.jsonl")
    return mantidos


def ja_feitas(caminho):
    feitas = set()
    if os.path.exists(caminho):
        with open(caminho, newline="", encoding="utf-8") as f:
            for r in csv.DictReader(f):
                if not r["erro"]:
                    feitas.add((int(r["concorrencia"]), int(r["req_id"])))
    return feitas


def rodar(a):
    prompts = carregar_prompts(a.prompts)
    concs = [int(c) for c in a.concorrencias.split(",")]
    if not saude(a.url):
        sys.exit(f"[carga] servidor não está pronto em {a.url}/health; rode ./iniciar-servidor.sh")
    if a.ctx_slot:
        prompts = filtrar_prompts(a.url, prompts, a.max_prompt_tokens, a.ctx_slot, a.n_predict,
                                  os.path.join(os.path.dirname(os.path.abspath(a.out)), "prompts-usados.txt"))
    feitas = ja_feitas(a.out)
    novo = not os.path.exists(a.out)
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    trava = threading.Lock()
    f = open(a.out, "a", newline="", encoding="utf-8")
    w = csv.DictWriter(f, fieldnames=CAMPOS)
    if novo:
        w.writeheader()
        f.flush()

    print(f"[carga] aquecimento: {a.warmup} requisições (descartadas)", flush=True)
    falhas_aq = 0
    for i in range(a.warmup):
        try:
            requisicao(a.url, prompts[i % len(prompts)][1], a.n_predict)
        except Exception as e:
            falhas_aq += 1
            print(f"[carga] aquecimento {i}: {type(e).__name__}: {e}", flush=True)
    if a.warmup and falhas_aq == a.warmup:
        sys.exit("[carga] todas as requisições de aquecimento falharam; veja ~/tg/llama-server.log")

    for c in concs:
        pend = [i for i in range(a.n) if (c, i) not in feitas]
        print(f"[carga] concorrência {c}: {len(pend)} de {a.n} pendentes", flush=True)
        if not pend:
            continue
        fila = list(reversed(pend))
        estado = {"ok": 0, "erro": 0, "ativos": 0, "seguidos": 0}
        t_ini = time.time()

        def pegar():
            with trava:
                if fila:
                    estado["ativos"] += 1
                    return fila.pop()
                return None

        def trabalhador(wid):
            # Mantém exatamente c requisições simultâneas até a última medida terminar:
            # quando a fila acaba, envia requisições de preenchimento (não gravadas).
            k = 0
            while True:
                i = pegar()
                if i is None:
                    with trava:
                        if estado["ativos"] == 0:
                            return
                    try:
                        requisicao(a.url, prompts[(wid * 7919 + k) % len(prompts)][1], a.n_predict)
                    except Exception:
                        pass
                    k += 1
                    continue
                pid, texto = prompts[i % len(prompts)]
                ini = agora()
                try:
                    r = requisicao(a.url, texto, a.n_predict)
                    erro = ""
                except Exception as e:  # registra e segue; reexecução refaz só os erros
                    r = dict(VAZIO)
                    erro = f"{type(e).__name__}: {e}"[:200]
                linha = {"vm": a.vm, "tee": a.tee, "concorrencia": c, "req_id": i, "prompt_id": pid,
                         "inicio_utc": ini, "fim_utc": agora(), "erro": erro, **r}
                with trava:
                    w.writerow(linha)
                    f.flush()
                    os.fsync(f.fileno())
                    estado["ativos"] -= 1
                    estado["erro" if erro else "ok"] += 1
                    estado["seguidos"] = estado["seguidos"] + 1 if erro else 0
                    feitos = estado["ok"] + estado["erro"]
                    if feitos % 50 == 0 or feitos == len(pend):
                        el = time.time() - t_ini
                        resta = el / feitos * (len(pend) - feitos)
                        print(f"[carga] c={c} {feitos}/{len(pend)} ok={estado['ok']} erro={estado['erro']} "
                              f"decorrido={el/60:.1f} min restante~{resta/60:.1f} min", flush=True)
                    if estado["seguidos"] >= 20:
                        fila.clear()
                        print("[carga] 20 erros seguidos: interrompendo este nível. Veja ~/tg/llama-server.log", flush=True)

        ts = [threading.Thread(target=trabalhador, args=(k,)) for k in range(c)]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
        if estado["seguidos"] >= 20:
            f.close()
            sys.exit(1)
    f.close()
    print(f"[carga] concluído: {a.out}")


def pct(v, p):
    v = sorted(v)
    k = (len(v) - 1) * p / 100
    lo, hi = int(k), min(int(k) + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def resumo(caminho):
    ultimo = {}  # (concorrencia, req_id) -> linha; uma falha refeita com sucesso conta como sucesso
    with open(caminho, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            k = (int(r["concorrencia"]), int(r["req_id"]))
            if k not in ultimo or not r["erro"]:
                ultimo[k] = r
    grupos = {}
    for (c, _), r in ultimo.items():
        g = grupos.setdefault(c, {"lat": [], "ttft": [], "tps": [], "erro": 0})
        if r["erro"]:
            g["erro"] += 1
            continue
        g["lat"].append(float(r["latencia_ms"]) / 1000)
        g["ttft"].append(float(r["ttft_ms"]))
        if r.get("tokens_por_s"):
            g["tps"].append(float(r["tokens_por_s"]))
    print(f"{'conc':>4} {'n':>6} {'erros':>5} {'lat_media_s':>11} {'p50_s':>7} {'p95_s':>7} {'ttft_ms':>8} {'decode_tok/s':>12}")
    for c in sorted(grupos):
        g = grupos[c]
        if not g["lat"]:
            print(f"{c:>4} {0:>6} {g['erro']:>5}")
            continue
        print(f"{c:>4} {len(g['lat']):>6} {g['erro']:>5} {statistics.mean(g['lat']):>11.2f} "
              f"{pct(g['lat'], 50):>7.2f} {pct(g['lat'], 95):>7.2f} {statistics.mean(g['ttft']):>8.1f} "
              f"{statistics.mean(g['tps']) if g['tps'] else float('nan'):>12.2f}")
    print("\nPiloto: use lat_media_s em c=1 como 't' na regra da seção 5.3 do roteiro.")
    if any(g["erro"] for g in grupos.values()):
        print("Há requisições com erro: rode a mesma fase de novo para refazer só as que falharam.")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--resumo", metavar="CSV", help="só mostra o resumo de um CSV já gravado")
    p.add_argument("--url", default="http://127.0.0.1:8080")
    p.add_argument("--prompts", default="prompts.jsonl")
    p.add_argument("--vm", default=os.uname().nodename)
    p.add_argument("--tee", default="nenhum")
    p.add_argument("--n", type=int, default=1000, help="requisições por nível de concorrência")
    p.add_argument("--concorrencias", default="1,2,4")
    p.add_argument("--warmup", type=int, default=20)
    p.add_argument("--n-predict", type=int, default=128)
    p.add_argument("--out", default="inferencia.csv")
    p.add_argument("--ctx-slot", type=int, default=0, help="contexto por slot (CTX/PARALLEL); se > 0, valida os prompts antes")
    p.add_argument("--max-prompt-tokens", type=int, default=512)
    a = p.parse_args()
    if a.resumo:
        resumo(a.resumo)
    else:
        rodar(a)


if __name__ == "__main__":
    main()
