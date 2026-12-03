<#
.SYNOPSIS
  Executa os 3 testes (redis, sysbench, mixed) em sequência para UM backend.
  Cada teste mede 10 minutos (-TotalSeconds 600). Rode uma vez com o Docker Desktop
  em WSL2 e outra em Docker VMM. Coloque este arquivo na pasta ExperimentosDocker.

.EXAMPLE
  .\run-all-tests.ps1 -Backend WSL2 -Run 1
  # (troque o backend nas configurações do Docker Desktop e reinicie)
  .\run-all-tests.ps1 -Backend DockerVMM -Run 1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('WSL2', 'DockerVMM')][string]$Backend,
    [int]$Run = 1,
    [int]$Containers = 20,
    [int]$RedisMB = 256,
    [int]$SysbenchMB = 256,         # potência de 2 (64, 128, 256, 512)
    [double]$SysbenchCpus = 0.5,    # CPUs por container sysbench
    [int]$TotalSeconds = 600,       # 10 minutos por teste
    [int]$BaselineSeconds = 60,
    [int]$LoadSeconds = 180,
    [int]$SampleInterval = 5,
    [int]$CooldownSeconds = 60,     # pausa entre testes (fora dos 10 min medidos)
    [switch]$ManualReset            # pede para você reiniciar o Docker Desktop ANTES de cada teste
)

$tests = 'redis', 'sysbench', 'mixed'
foreach ($t in $tests) {
    if ($ManualReset) {
        Write-Host ''
        Write-Host "=== Preparando o teste '$t' ===" -ForegroundColor Cyan
        Write-Host '1) Feche o Docker Desktop (ícone da bandeja > Quit Docker Desktop)'
        Write-Host '2) Neste PowerShell, rode:  wsl --shutdown'
        Write-Host '3) Abra o Docker Desktop e espere "Engine running"'
        Read-Host 'Pressione Enter quando o Docker estiver pronto'
        Write-Host 'Aguardando 120 s com o Docker ocioso...' -ForegroundColor Yellow
        Start-Sleep -Seconds 120
    }
    & (Join-Path $PSScriptRoot 'run-test.ps1') `
        -Test $t -Backend $Backend -Run $Run -Containers $Containers `
        -RedisMB $RedisMB -SysbenchMB $SysbenchMB -SysbenchCpus $SysbenchCpus `
        -TotalSeconds $TotalSeconds -BaselineSeconds $BaselineSeconds -LoadSeconds $LoadSeconds `
        -SampleInterval $SampleInterval

    if (-not $ManualReset -and $t -ne $tests[-1]) {
        Write-Host "Aguardando $CooldownSeconds s antes do próximo teste..." -ForegroundColor Yellow
        Start-Sleep -Seconds $CooldownSeconds
    }
}
Write-Host "Todos os testes do backend $Backend (run $Run) concluídos." -ForegroundColor Green
