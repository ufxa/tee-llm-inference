#!/usr/bin/env python3
"""Análise dos resultados do TwinGuard (Fase 5, na máquina local).

Lê resultados/<vm>/*.csv (copiados por infra/09-coletar.sh) e gera, em analise/saida/:
  inferencia_resumo.csv  média, p50, p95, p99 de latência e TTFT, tokens/s, com IC 95% (bootstrap)
  overhead.csv           overhead do TEE sobre a baseline de mesma CPU, com IC 95%
  atestacao_resumo.csv, aes_resumo.csv, audit_resumo.csv, rtt_resumo.csv
  relatorio.md           tudo junto, pronto para conferir os números do artigo

  python3 analise.py --resultados ../resultados --saida saida
Requer: pandas, numpy.
"""
import argparse
import glob
import os

import numpy as np
import pandas as pd

PARES = {"tg-tdx": "tg-base-intel", "tg-snp": "tg-base-amd", "tg-sgx": "tg-base-sgx"}
B = 2000
RNG = np.random.default_rng(42)


def ler(resultados, nome):
    arqs = sorted(glob.glob(os.path.join(resultados, "**", nome), recursive=True))
    if not arqs:
        return pd.DataFrame()
    return pd.concat([pd.read_csv(a) for a in arqs], ignore_index=True)


def ic(v, fn):
    v = np.asarray(v, dtype=float)
    if len(v) < 2:
        return np.nan, np.nan
    amostras = [fn(RNG.choice(v, len(v))) for _ in range(B)]
    return np.percentile(amostras, 2.5), np.percentile(amostras, 97.5)


def p95(v):
    return np.percentile(v, 95)


def deduplicar(df):
    """Uma linha por (vm, concorrência, req_id): se a requisição falhou e depois foi refeita com sucesso, vale o sucesso."""
    df = df.copy()
    df["erro"] = df["erro"].fillna("")
    df["_ok"] = (df["erro"] == "").astype(int)
    df = df.sort_values("_ok").drop_duplicates(["vm", "concorrencia", "req_id"], keep="last")
    return df.drop(columns="_ok")


def resumo_inferencia(df):
    df = deduplicar(df)
    ok = df[df["erro"] == ""].copy()
    ok["latencia_s"] = ok["latencia_ms"] / 1000
    linhas = []
    for (vm, tee, c), g in ok.groupby(["vm", "tee", "concorrencia"]):
        lat = g["latencia_s"].to_numpy()
        lo, hi = ic(lat, np.mean)
        plo, phi = ic(lat, p95)
        linhas.append({
            "vm": vm, "tee": tee, "concorrencia": c, "n": len(g),
            "erros_finais": int(((df["vm"] == vm) & (df["concorrencia"] == c) & (df["erro"] != "")).sum()),
            "lat_media_s": lat.mean(), "lat_media_ic95": f"[{lo:.3f}, {hi:.3f}]",
            "lat_p50_s": np.percentile(lat, 50), "lat_p95_s": p95(lat), "lat_p95_ic95": f"[{plo:.3f}, {phi:.3f}]",
            "lat_p99_s": np.percentile(lat, 99),
            "ttft_media_ms": g["ttft_ms"].mean(), "ttft_p95_ms": np.percentile(g["ttft_ms"], 95),
            "decode_tok_s_media": g["tokens_por_s"].mean(),
            "e2e_tok_s_media": g["tokens_por_s_e2e"].mean() if "tokens_por_s_e2e" in g else np.nan,
            # Lei de Little: vazão = concorrência / latência média (não é afetada por pausas na medição)
            "vazao_req_por_s": c / lat.mean(),
        })
    return pd.DataFrame(linhas)


def overhead(df):
    df = deduplicar(df)
    ok = df[df["erro"] == ""]
    linhas = []
    for tee_vm, base_vm in PARES.items():
        for c in sorted(ok["concorrencia"].unique()):
            t = ok[(ok.vm == tee_vm) & (ok.concorrencia == c)]["latencia_ms"].to_numpy()
            b = ok[(ok.vm == base_vm) & (ok.concorrencia == c)]["latencia_ms"].to_numpy()
            if len(t) < 2 or len(b) < 2:
                continue
            for nome, fn in (("media", np.mean), ("p95", p95)):
                pt = (fn(t) / fn(b) - 1) * 100
                am = [(fn(RNG.choice(t, len(t))) / fn(RNG.choice(b, len(b))) - 1) * 100 for _ in range(B)]
                linhas.append({"tee": tee_vm, "baseline": base_vm, "concorrencia": c, "metrica": f"latencia_{nome}",
                               "overhead_pct": pt, "ic95_inf": np.percentile(am, 2.5), "ic95_sup": np.percentile(am, 97.5),
                               "n_tee": len(t), "n_base": len(b)})
    return pd.DataFrame(linhas)


def resumo_generico(df, chaves, valor="ms"):
    if df.empty:
        return df
    if "ok" in df:
        df = df[df["ok"] == 1]
    g = df.groupby(chaves)[valor]
    return g.agg(n="count", media="mean", mediana="median",
                 p95=lambda v: np.percentile(v, 95), p99=lambda v: np.percentile(v, 99),
                 desvio="std").reset_index()


def tabela(df):
    try:
        return df.to_markdown(index=False)
    except ImportError:  # pacote tabulate ausente
        return "```\n" + df.to_string(index=False) + "\n```"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--resultados", default="../resultados")
    p.add_argument("--saida", default="saida")
    a = p.parse_args()
    os.makedirs(a.saida, exist_ok=True)
    rel = ["# TwinGuard: resumo dos resultados medidos\n"]

    achados = glob.glob(os.path.join(a.resultados, "**", "*.csv"), recursive=True)
    if not achados:
        raise SystemExit(f"nenhum CSV encontrado em {a.resultados}/ (rodou infra/09-coletar.sh?)")
    print(f"{len(achados)} arquivos CSV encontrados em {a.resultados}/")
    inf = ler(a.resultados, "inferencia.csv")
    if not inf.empty:
        r = resumo_inferencia(inf)
        o = overhead(inf)
        r.to_csv(os.path.join(a.saida, "inferencia_resumo.csv"), index=False)
        o.to_csv(os.path.join(a.saida, "overhead.csv"), index=False)
        rel += ["## Inferência\n", tabela(r.round(3)), "\n",
                "## Overhead do TEE sobre a baseline de mesma CPU (%)\n",
                tabela(o.round(2)) if not o.empty else "_faltam pares completos_", "\n"]

    blocos = [("atestacao.csv", ["vm", "tee", "etapa"], "ms", "Atestação (ms)"),
              ("aes.csv", ["vm", "tee", "operacao"], "mb_por_s", "AES-256-GCM, blocos de 256 MB (MB/s)"),
              ("audit.csv", ["vm", "tee", "operacao"], "ms", "Audit Agent (ms)"),
              ("rtt.csv", ["vm", "tee", "destino"], "ms", "RTT entre CVMs (ms)")]
    for arq, chaves, valor, titulo in blocos:
        df = ler(a.resultados, arq)
        if df.empty:
            continue
        if arq == "aes.csv":
            df = df[(df["bloco"] == "total") & (df["rep"] > 0)]  # rep 0 = aquecimento
        s = resumo_generico(df, chaves, valor)
        s.to_csv(os.path.join(a.saida, arq.replace(".csv", "_resumo.csv")), index=False)
        rel += [f"## {titulo}\n", tabela(s.round(4)), "\n"]

    with open(os.path.join(a.saida, "relatorio.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(rel))
    print(f"saídas em {a.saida}/ (relatorio.md, *_resumo.csv, overhead.csv)")


if __name__ == "__main__":
    main()
