#!/usr/bin/env python3
"""
Lê os CSVs gerados por run-test.ps1 (pasta 'resultados') e produz:
  graficos/fig1_<teste>_linha_do_tempo.png   -> evolução da memória (média ± desvio entre runs)
  graficos/fig2_recuperacao_<metrica>.png     -> % da memória devolvida após o teardown
  graficos/fig3_resumo_barras.png             -> comparação WSL2 x Docker VMM
  graficos/resumo_metricas.csv                -> tabela com as métricas por teste/backend
  graficos/validacao_execucoes.csv            -> checagens (containers rodando, OOM, memória do Redis)

Tudo é lido/gravado na pasta onde este script está (ExperimentosDocker):
  resultados/  (entrada)   |   graficos/  (saída)

Uso:
  pip install pandas numpy matplotlib
  python analisar_resultados.py
"""
import argparse
import glob
import os
import sys
import warnings

import matplotlib
matplotlib.use("Agg")
from scipy import stats
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd

BASE_DIR = os.path.dirname(os.path.abspath(__file__))

TEST_LABELS = {
    "redis": "Teste 1 — 20× Redis",
    "sysbench": "Teste 2 — 20× Sysbench",
    "mixed": "Teste 3 — 10× Redis + 10× Sysbench",
}
BACKEND_COLORS = {"WSL2": "#1f77b4", "DockerVMM": "#d95f02"}
TIMELINE_METRICS = {
    "vm_total_mb": "Memória dos processos da VM no host (MB)",
    "host_used_mb": "Memória usada no host Windows (MB)",
    "guest_used_mb": "Memória usada dentro da VM do Docker (Linux) (MB)",
    "guest_cached_mb": "Page cache dentro da VM do Docker (Linux) (MB)",
}
RECOVERY_METRICS = ["vm_total_mb", "host_used_mb"]
MAIN_METRIC = "vm_total_mb"
MIN_AMPLITUDE_MB = 200   # abaixo disso a "recuperação %" não tem significado (só ruído)
MIN_N_TTEST = 2            # mínimo de repetições por grupo para calcular o t-test


# ----------------------------------------------------------------- carga de dados
def load_samples(folder):
    files = sorted(glob.glob(os.path.join(folder, "*_samples.csv")))
    if not files:
        sys.exit(f"Nenhum *_samples.csv encontrado em '{folder}'.")
    frames = []
    for f in files:
        df = pd.read_csv(f, encoding="utf-8-sig")
        df["source"] = os.path.basename(f)     # identifica cada execução
        frames.append(df)
    df = pd.concat(frames, ignore_index=True)
    # Windows em pt-BR pode gravar decimais com vírgula ("12,5"): converte tudo que for numérico.
    text_cols = {"timestamp", "test", "backend", "phase", "source"}
    for col in df.columns:
        if col not in text_cols and not pd.api.types.is_numeric_dtype(df[col]):
            df[col] = pd.to_numeric(df[col].astype(str).str.replace(",", ".", regex=False), errors="coerce")
    load_start = df[df["phase"] == "load"].groupby("source")["elapsed_s"].min()
    df["t_rel"] = df["elapsed_s"] - df["source"].map(load_start)   # 0 = início da carga
    return df


def load_events(folder):
    files = sorted(glob.glob(os.path.join(folder, "*_events.csv")))
    if not files:
        return pd.DataFrame()
    return pd.concat(
        [pd.read_csv(f, encoding="utf-8-sig").assign(source=os.path.basename(f)) for f in files],
        ignore_index=True,
    )


# ----------------------------------------------------------------- métricas
def first_cross(x, y, threshold):
    idx = np.where(np.asarray(y) >= threshold)[0]
    return float(np.asarray(x)[idx[0]]) if len(idx) else np.nan


def analyse_run(run_df, metric):
    """Retorna (dict de métricas, (x, pct_recuperado)) de uma execução."""
    base = run_df.loc[run_df["phase"] == "baseline", metric].mean()
    load = run_df.loc[run_df["phase"] == "load", metric]
    peak = load.rolling(3, min_periods=1).median().max()   # mediana móvel reduz picos espúrios
    rec = run_df[run_df["phase"] == "recovery"].sort_values("phase_elapsed_s")
    amp = peak - base
    result = dict(baseline_mb=base, peak_mb=peak, amplitude_mb=amp,
                  final_mb=np.nan, residual_mb=np.nan, reclaimed_pct=np.nan,
                  t50_s=np.nan, t90_s=np.nan)
    if rec.empty or not (amp >= MIN_AMPLITUDE_MB):
        return result, (np.array([]), np.array([]))
    x = rec["phase_elapsed_s"].to_numpy()
    smooth = rec[metric].rolling(3, min_periods=1).median().to_numpy()
    pct = (peak - smooth) / amp * 100
    tail = rec.loc[rec["phase_elapsed_s"] >= x.max() - 60, metric].mean()   # último minuto
    result.update(
        final_mb=tail,
        residual_mb=tail - base,
        reclaimed_pct=(peak - tail) / amp * 100,
        t50_s=first_cross(x, pct, 50),
        t90_s=first_cross(x, pct, 90),
    )
    return result, (x, pct)


def drop_invalid_runs(df, events):
    """Descarta execuções em que nem todos os containers de carga ficaram rodando."""
    if events.empty:
        return df
    chk = events[events["event"] == "CHECK_CONTAINERS_RUNNING"]
    bad = set()
    for _, r in chk.iterrows():
        try:
            running, expected = str(r["detail"]).split("/")
            if int(running) < int(expected):
                bad.add(str(r["source"]).replace("_events.csv", ""))
                print(f"[INVÁLIDA] {r['source']}: só {running}/{expected} containers rodando ao fim da carga -> excluída.")
        except ValueError:
            continue
    if not bad:
        return df
    base = df["source"].str.replace("_samples.csv", "", regex=False)
    return df[~base.isin(bad)].copy()


def mean_curve(runs_x, runs_y, step):
    """Interpola cada run numa grade comum e devolve média e desvio."""
    runs = [(x, y) for x, y in zip(runs_x, runs_y) if len(x) > 1]
    if not runs:
        return None, None, None
    lo = min(x.min() for x, _ in runs)
    hi = max(x.max() for x, _ in runs)
    grid = np.arange(lo, hi + step, step)
    mat = np.vstack([np.interp(grid, x, y, left=np.nan, right=np.nan) for x, y in runs])
    with warnings.catch_warnings():
        warnings.simplefilter("ignore")
        return grid, np.nanmean(mat, axis=0), np.nanstd(mat, axis=0)


# ----------------------------------------------------------------- gráficos
def plot_timeline(df, test, out_dir, step):
    sub = df[df["test"] == test]
    if sub.empty:
        return
    fig, axes = plt.subplots(2, 2, figsize=(14, 8), sharex=True)
    td = sub[sub["phase"] == "teardown"].groupby("source")["t_rel"].min().median()
    for ax, (metric, label) in zip(axes.ravel(), TIMELINE_METRICS.items()):
        for backend, g in sub.groupby("backend"):
            xs = [r["t_rel"].to_numpy() for _, r in g.groupby("source")]
            ys = [r[metric].to_numpy(dtype=float) for _, r in g.groupby("source")]
            grid, mu, sd = mean_curve(xs, ys, step)
            if grid is None:
                continue
            color = BACKEND_COLORS.get(backend)
            ax.plot(grid / 60, mu, label=f"{backend} (n={g['source'].nunique()})", color=color, lw=2)
            ax.fill_between(grid / 60, mu - sd, mu + sd, color=color, alpha=0.2)
        ax.axvline(0, ls="--", c="gray", lw=1)
        if pd.notna(td):
            ax.axvline(td / 60, ls="--", c="gray", lw=1)
            ax.axvspan(0, td / 60, color="gray", alpha=0.08, label="carga")
        ax.set_title(label, fontsize=10)
        ax.set_ylabel("MB")
        ax.grid(alpha=0.3)
    for ax in axes[1]:
        ax.set_xlabel("Minutos desde o início da carga (0 = início; 2ª linha tracejada = remoção dos containers)")
    axes[0, 0].legend()
    fig.suptitle(TEST_LABELS.get(test, test), fontsize=14, fontweight="bold")
    fig.tight_layout()
    fig.savefig(os.path.join(out_dir, f"fig1_{test}_linha_do_tempo.png"), dpi=150)
    plt.close(fig)


def plot_recovery(df, metric, out_dir, step):
    tests = [t for t in TEST_LABELS if t in df["test"].unique()]
    fig, axes = plt.subplots(1, len(tests), figsize=(6 * len(tests), 4.5), sharey=True, squeeze=False)
    for ax, test in zip(axes[0], tests):
        sub = df[df["test"] == test]
        for backend, g in sub.groupby("backend"):
            xs, ys = [], []
            for _, r in g.groupby("source"):
                _, (x, pct) = analyse_run(r, metric)
                xs.append(x); ys.append(pct)
            grid, mu, sd = mean_curve(xs, ys, step)
            if grid is None:
                continue
            color = BACKEND_COLORS.get(backend)
            ax.plot(grid / 60, mu, color=color, lw=2, label=f"{backend} (n={g['source'].nunique()})")
            ax.fill_between(grid / 60, mu - sd, mu + sd, color=color, alpha=0.2)
        ax.axhline(50, ls=":", c="gray"); ax.axhline(90, ls=":", c="gray")
        ax.set_title(TEST_LABELS[test], fontsize=11)
        ax.set_xlabel("Minutos após remover os containers")
        ax.grid(alpha=0.3)
        ax.legend()
    axes[0, 0].set_ylabel("% da memória de pico já devolvida")
    fig.suptitle(f"Recuperação de memória — {TIMELINE_METRICS.get(metric, metric)}", fontweight="bold")
    fig.tight_layout()
    fig.savefig(os.path.join(out_dir, f"fig2_recuperacao_{metric}.png"), dpi=150)
    plt.close(fig)


def build_summary(df):
    rows = []
    for (test, backend, source), r in df.groupby(["test", "backend", "source"]):
        for metric in RECOVERY_METRICS:
            res, _ = analyse_run(r, metric)
            rows.append(dict(test=test, backend=backend, source=source, metric=metric, **res))
    per_run = pd.DataFrame(rows)
    cols = ["baseline_mb", "peak_mb", "amplitude_mb", "final_mb", "residual_mb",
            "reclaimed_pct", "t50_s", "t90_s"]
    agg = per_run.groupby(["test", "backend", "metric"])[cols].agg(["mean", "std"])
    agg.columns = [f"{a}_{b}" for a, b in agg.columns]
    agg["n_runs"] = per_run.groupby(["test", "backend", "metric"]).size()
    return per_run, agg.reset_index()


def ttest_backends(per_run, out_dir):
    """Teste t de Student (independente, bicaudal) WSL2 vs DockerVMM para cada teste/métrica.
    Salva tabela CSV e imprime resultado no terminal."""
    rows = []
    for (test, metric), g in per_run.groupby(["test", "metric"]):
        a = g[g["backend"] == "WSL2"]["reclaimed_pct"].dropna()
        b = g[g["backend"] == "DockerVMM"]["reclaimed_pct"].dropna()
        if len(a) < MIN_N_TTEST or len(b) < MIN_N_TTEST:
            continue
        t_stat, p_val = stats.ttest_ind(a, b, equal_var=False)  # Welch's t-test
        df_val = (a.var(ddof=1)/len(a) + b.var(ddof=1)/len(b))**2 / (
            (a.var(ddof=1)/len(a))**2/(len(a)-1) + (b.var(ddof=1)/len(b))**2/(len(b)-1))
        ci_a = stats.t.interval(0.95, df=len(a)-1, loc=a.mean(), scale=stats.sem(a))
        ci_b = stats.t.interval(0.95, df=len(b)-1, loc=b.mean(), scale=stats.sem(b))
        sig = "SIM" if p_val < 0.05 else "não"
        rows.append(dict(
            test=test, metric=metric,
            n_wsl2=len(a), mean_wsl2=round(a.mean(),2), ci95_wsl2=f"[{ci_a[0]:.1f}, {ci_a[1]:.1f}]",
            n_vmm=len(b),  mean_vmm=round(b.mean(),2),  ci95_vmm=f"[{ci_b[0]:.1f}, {ci_b[1]:.1f}]",
            t_stat=round(t_stat,3), df=round(df_val,1), p_value=round(p_val,4),
            significativo_95pct=sig
        ))
    df_t = pd.DataFrame(rows)
    if df_t.empty:
        print("Repetições insuficientes para o teste t (mínimo 2 por grupo).")
        return df_t
    df_t.to_csv(os.path.join(out_dir, "ttest_resultados.csv"), index=False)
    print("\n=== Teste t de Student (Welch, bicaudal, IC 95%) — % memória devolvida ===")
    print(df_t[["test","metric","n_wsl2","mean_wsl2","n_vmm","mean_vmm","t_stat","p_value","significativo_95pct"]].to_string(index=False))
    return df_t


def plot_bars(summary, out_dir):
    s = summary[summary["metric"] == MAIN_METRIC]
    tests = [t for t in TEST_LABELS if t in s["test"].unique()]
    backends = [b for b in BACKEND_COLORS if b in s["backend"].unique()]
    panels = [
        ("reclaimed_pct", "% do pico devolvido ao final (↑ melhor)"),
        ("residual_mb", "Memória residual vs. baseline (MB) (↓ melhor)"),
        ("t50_s", "Tempo para devolver 50% (s) (↓ melhor)"),
    ]
    fig, axes = plt.subplots(1, 3, figsize=(16, 4.8))
    width = 0.8 / max(len(backends), 1)
    for ax, (col, title) in zip(axes, panels):
        for i, b in enumerate(backends):
            means, errs = [], []
            for t in tests:
                row = s[(s["test"] == t) & (s["backend"] == b)]
                means.append(row[f"{col}_mean"].iloc[0] if len(row) else np.nan)
                n   = row["n_runs"].iloc[0] if len(row) else 1
                std = row[f"{col}_std"].iloc[0] if len(row) else np.nan
                # IC 95% = t_{n-1,0.975} * sem ; fallback para std quando n<2
                if pd.notna(std) and n >= 2:
                    sem_v = std / np.sqrt(n)
                    t_crit = stats.t.ppf(0.975, df=n-1)
                    errs.append(t_crit * sem_v)
                else:
                    errs.append(0 if pd.isna(std) else std)
            x = np.arange(len(tests)) + i * width - 0.4 + width / 2
            vals = np.nan_to_num(means)
            ax.bar(x, vals, width, yerr=errs, capsize=3, label=b, color=BACKEND_COLORS.get(b))
            for xi, m, v in zip(x, means, vals):
                if pd.isna(m):
                    ax.text(xi, 0, "não atingiu", ha="center", va="bottom", fontsize=8, rotation=90)
        ax.set_xticks(np.arange(len(tests)))
        ax.set_xticklabels([TEST_LABELS[t].split("—")[0].strip() for t in tests])
        ax.set_title(title, fontsize=10)
        ax.grid(axis="y", alpha=0.3)
    axes[0].legend()
    fig.suptitle(f"Resumo — métrica principal: {TIMELINE_METRICS[MAIN_METRIC]}\n(barras de erro = IC 95%)", fontweight="bold")
    fig.tight_layout()
    fig.savefig(os.path.join(out_dir, "fig3_resumo_barras.png"), dpi=150)
    plt.close(fig)


def validation_table(events, out_dir):
    if events.empty:
        return
    chk = events[events["event"].astype(str).str.startswith("CHECK_")]
    if chk.empty:
        return
    table = chk.pivot_table(index=["source", "test", "backend", "run"], columns="event",
                            values="detail", aggfunc="first").reset_index()
    table.to_csv(os.path.join(out_dir, "validacao_execucoes.csv"), index=False)
    print("\n=== Validação das execuções (a carga realmente aconteceu?) ===")
    print(table.drop(columns=["source"]).to_string(index=False))


# ----------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", default=os.path.join(BASE_DIR, "resultados"))
    ap.add_argument("--output", default=os.path.join(BASE_DIR, "graficos"))
    ap.add_argument("--step", type=float, default=5.0, help="passo (s) da grade de interpolação")
    args = ap.parse_args()

    os.makedirs(args.output, exist_ok=True)
    df = load_samples(args.input)
    events = load_events(args.input)
    print(f"{df['source'].nunique()} execuções carregadas, {len(df)} amostras.")
    df = drop_invalid_runs(df, events)
    if df.empty:
        sys.exit("Nenhuma execução válida para analisar.")

    for test in TEST_LABELS:
        plot_timeline(df, test, args.output, args.step)
    for metric in RECOVERY_METRICS:
        plot_recovery(df, metric, args.output, args.step)

    per_run, summary = build_summary(df)
    per_run.to_csv(os.path.join(args.output, "resumo_por_execucao.csv"), index=False)
    summary.to_csv(os.path.join(args.output, "resumo_metricas.csv"), index=False)
    df_ttest = ttest_backends(per_run, args.output)
    plot_bars(summary, args.output)
    validation_table(events, args.output)

    weak = per_run[(per_run["metric"] == MAIN_METRIC) & (per_run["amplitude_mb"].fillna(0) < 100)]
    if not weak.empty:
        print("\n[AVISO] 'vm_total_mb' variou menos de 100 MB nestas execuções. "
              "O ProcessPattern provavelmente não captura o processo da VM; "
              "use host_used_mb como métrica ou ajuste o padrão:")
        print(weak[["test", "backend", "source", "amplitude_mb"]].to_string(index=False))

    print(f"\nGráficos e tabelas salvos em: {os.path.abspath(args.output)}")


if __name__ == "__main__":
    main()
