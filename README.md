# Memory Reclamation: Docker VMM vs. WSL2

Avaliação experimental do mecanismo de recuperação de memória (*memory reclamation*)
do Docker Desktop para Windows 11, comparando os backends **WSL2** e **Docker VMM**.

## Pergunta de pesquisa

Como o mecanismo de recuperação de memória do Docker VMM se comporta em comparação
com o WSL2 após períodos de elevado uso de memória por containers?

## Estrutura do repositório

```
Memory-Reclamation-Docker/
├── scripts/
│   ├── run-test.ps1          # executa um teste (redis, sysbench ou mixed)
│   ├── run-all-tests.ps1     # executa os 3 testes em sequência para um backend
│   └── analisar_resultados.py# gera gráficos e tabelas a partir dos CSVs
├── resultados/
│   ├── resumo_por_execucao.csv
│   ├── ttest_resultados.csv
│   └── validacao_execucoes.csv
├── graficos/
│   ├── fig1_redis_linha_do_tempo.png
│   ├── fig1_sysbench_linha_do_tempo.png
│   ├── fig1_mixed_linha_do_tempo.png
│   ├── fig2_recuperacao_vm_total_mb.png
│   ├── fig2_recuperacao_host_used_mb.png
│   └── fig3_resumo_barras.png
└── README.md
```

## Ambiente experimental

| Componente | Especificação |
|---|---|
| Sistema operacional | Windows 11 |
| Docker Desktop | 4.97.0 |
| RAM do host | 16 GB |
| CPUs da VM | 12 (ambos os backends) |
| RAM da VM — WSL2 | ~7877 MB |
| RAM da VM — Docker VMM | ~7999 MB |
| Repetições por backend | 15 (n = 15) |
| Total de execuções | 90 |

## Como reproduzir os testes

### Pré-requisitos

- Windows 11 com Docker Desktop 4.97.0+
- PowerShell (Administrador)
- Python 3.12+ com `pandas`, `numpy`, `matplotlib`, `scipy`

> **Nota:** se o Python do Windows bloquear as DLLs do pandas, rode o script dentro
> do Docker:
> ```powershell
> docker run --rm -v "C:\ExperimentosDocker:/app" -w /app python:3.12-slim `
>   sh -c "pip install pandas numpy matplotlib scipy -q && python analisar_resultados.py"
> ```

### Executar os testes

```powershell
# Liberar execução de scripts
Set-ExecutionPolicy -Scope Process Bypass

# Rodar os 3 testes para o WSL2 (backend ativo no Docker Desktop)
.\scripts\run-all-tests.ps1 -Backend WSL2 -Run 1 -RedisMB 192 -SysbenchMB 256 -ManualReset

# Trocar para Docker VMM em Settings > General > Virtual Machine Manager
.\scripts\run-all-tests.ps1 -Backend DockerVMM -Run 1 -RedisMB 192 -SysbenchMB 256 -ManualReset
```

### Gerar gráficos e análise estatística

```powershell
python .\scripts\analisar_resultados.py
```

Os resultados ficam em `graficos/`, incluindo `ttest_resultados.csv` com o
teste t de Student de Welch (IC 95%).

## Principais resultados (n = 15 por backend)

| Teste | WSL2 (% devolvida) | Docker VMM (% devolvida) | p-valor | Significativo? |
|---|---|---|---|---|
| 1 — 20× Redis | 89,6 % | 66,0 % | < 0,0001 | ✅ SIM |
| 2 — 20× Sysbench | 105,5 % | 121,8 % | < 0,0001 | ✅ SIM* |
| 3 — Misto | 99,0 % | 93,7 % | 0,0017 | ✅ SIM |

\* Valores acima de 100 % são artefatos do baseline — ver relatório completo.

**Conclusão:** para workloads com dados persistidos em RAM (Redis), o WSL2 recupera
memória de forma significativamente mais eficiente que o Docker VMM.
