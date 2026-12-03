<#
.SYNOPSIS
  Mede a recuperação de memória (memory reclamation) do Docker Desktop após um período
  de uso elevado de memória por containers. Compara WSL2 x Docker VMM.

.DESCRIPTION
  Duração TOTAL medida: -TotalSeconds (padrão 600 s = 10 min), dividida em:
    1) baseline : Docker ocioso (só o container monitor)              -> -BaselineSeconds (60 s)
    2) load     : sobe os containers e mantém a carga                  -> -LoadSeconds (180 s)
    3) teardown : remove todos os containers de carga                  -> alguns segundos
    4) recovery : Docker ocioso; usa TODO o tempo que sobrar até fechar 10 min (~5,5 min)
  (o download de imagens e o build do sysbench acontecem ANTES e não contam nos 10 min)

  Tudo fica na pasta onde os scripts estão (ExperimentosDocker):
    .\resultados\  CSVs   |   .\build\  arquivos temporários do sysbench

  Gera dois CSVs em .\resultados :
    *_samples.csv : série temporal (uma linha a cada -SampleInterval segundos)
    *_events.csv  : log do que foi feito (metadados, ações, validações)

.EXAMPLE
  .\run-test.ps1 -Test redis -Backend WSL2 -Run 1
  .\run-test.ps1 -Test mixed -Backend DockerVMM -Run 2
  # teste rápido de para confirmar que está tudo funcionando corretamente:
  .\run-test.ps1 -Test redis -Backend WSL2 -Containers 4 -TotalSeconds 150 -BaselineSeconds 10 -LoadSeconds 30
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('redis', 'sysbench', 'mixed')][string]$Test,
    [Parameter(Mandatory)][ValidateSet('WSL2', 'DockerVMM')][string]$Backend,
    [int]$Run = 1,
    [int]$Containers = 20,
    [int]$RedisMB = 256,          # dados gravados em cada Redis
    [int]$SysbenchMB = 256,       # bloco de memória de cada sysbench (DEVE ser potência de 2: 64, 128, 256, 512)
    [double]$SysbenchCpus = 0.5,  # limite de CPU por container sysbench: deixa folga para o Docker responder
    [int]$TotalSeconds = 600,     # duração total medida (10 min)
    [int]$BaselineSeconds = 60,
    [int]$LoadSeconds = 180,      # a recuperação usa o tempo restante até $TotalSeconds
    [int]$SampleInterval = 5,
    [string]$OutDir = (Join-Path $PSScriptRoot 'resultados'),
    # Processos do host somados na métrica "vm_total_mb". Ajuste após rodar o passo de descoberta.
    [string]$ProcessPattern = '^(vmmem.*|vmwp|wsl.*|com\.docker\..*|docker.*|Docker Desktop.*)$'
)

# Garante ponto decimal nos CSVs, mesmo em Windows pt-BR
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

$ErrorActionPreference = 'Continue'   # comandos nativos (docker) são checados via $LASTEXITCODE
$RedisImage    = 'redis:7-alpine'
$SysbenchImage = 'bench-sysbench:1'
$MonitorName   = 'bench_monitor'

# ----------------------------------------------------------------- helpers
function Test-Exit([string]$What) {
    if ($LASTEXITCODE -ne 0) { throw "Falha: $What (exit code $LASTEXITCODE)" }
}

$script:Phase = 'init'
$script:PhaseStart = 0.0
$sw = [System.Diagnostics.Stopwatch]::StartNew()

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp      = Get-Date -Format 'yyyyMMdd_HHmmss'
$base       = "{0}_{1}_run{2}_{3}" -f $Test, $Backend, $Run, $stamp
$SamplesCsv = Join-Path $OutDir "${base}_samples.csv"
$EventsCsv  = Join-Path $OutDir "${base}_events.csv"

function Save-Event([string]$Name, [string]$Detail = '') {
    [pscustomobject][ordered]@{
        timestamp = (Get-Date -Format 'o')
        elapsed_s = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        test = $Test; backend = $Backend; run = $Run
        phase = $script:Phase; event = $Name; detail = $Detail
    } | Export-Csv -Path $EventsCsv -Append -NoTypeInformation -Encoding UTF8
    Write-Host ("  [evento] {0}: {1}" -f $Name, $Detail) -ForegroundColor DarkGray
}

function Enter-Phase([string]$Name) {
    $script:Phase = $Name
    $script:PhaseStart = $sw.Elapsed.TotalSeconds
    Save-Event 'PHASE_START' $Name
}

$hostTotalMB = [math]::Round((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize / 1024)

function Save-Sample {
    $now = $sw.Elapsed.TotalSeconds

    # Memória do host (AvailableMBytes inclui o cache "standby"; independe do idioma do Windows)
    $avail = [double](Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory).AvailableMBytes

    # Processos do host relacionados ao Docker/VM
    $procs  = @(Get-Process | Where-Object { $_.ProcessName -match $ProcessPattern })
    $vmmem  = [double]($procs | Where-Object { $_.ProcessName -like 'vmmem*' } | Measure-Object WorkingSet64 -Sum).Sum
    $all    = [double]($procs | Measure-Object WorkingSet64 -Sum).Sum
    $other  = $all - $vmmem

    # Memória vista de dentro da VM Linux (/proc/meminfo é o da VM, não do container)
    $g = @{}
    $raw = docker exec $MonitorName cat /proc/meminfo 2>$null
    foreach ($l in $raw) {
        if ($l -match '^(MemTotal|MemFree|MemAvailable|Cached):\s+(\d+)') {
            $g[$Matches[1]] = [math]::Round([double]$Matches[2] / 1024, 1)
        }
    }
    $guestUsed = $null
    if ($g.ContainsKey('MemTotal') -and $g.ContainsKey('MemAvailable')) {
        $guestUsed = [math]::Round($g['MemTotal'] - $g['MemAvailable'], 1)
    }

    $running = @(docker ps -q --filter "name=^bench_(redis|sb)_" 2>$null).Count

    $row = [pscustomobject][ordered]@{
        timestamp          = (Get-Date -Format 'o')
        elapsed_s          = [math]::Round($now, 1)
        phase_elapsed_s    = [math]::Round($now - $script:PhaseStart, 1)
        test               = $Test
        backend            = $Backend
        run                = $Run
        phase              = $script:Phase
        containers_running = $running
        host_total_mb      = $hostTotalMB
        host_available_mb  = [math]::Round($avail, 1)
        host_used_mb       = [math]::Round($hostTotalMB - $avail, 1)
        vmmem_mb           = [math]::Round($vmmem / 1MB, 1)
        other_docker_mb    = [math]::Round($other / 1MB, 1)
        vm_total_mb        = [math]::Round($all / 1MB, 1)
        guest_total_mb     = $g['MemTotal']
        guest_free_mb      = $g['MemFree']
        guest_available_mb = $g['MemAvailable']
        guest_cached_mb    = $g['Cached']
        guest_used_mb      = $guestUsed
    }
    $row | Export-Csv -Path $SamplesCsv -Append -NoTypeInformation -Encoding UTF8
    Write-Host ("[{0,-8}] t={1,6:N0}s  VM(host)={2,7:N0} MB  host usado={3,7:N0} MB  guest usado={4,7:N0} MB  ctrs={5}" -f `
        $script:Phase, $now, $row.vm_total_mb, $row.host_used_mb, $guestUsed, $running)
}

function Invoke-SampleLoop([int]$Seconds) {
    $end = $sw.Elapsed.TotalSeconds + $Seconds
    while ($sw.Elapsed.TotalSeconds -lt $end) {
        $t0 = $sw.Elapsed.TotalSeconds
        Save-Sample
        $wait = $SampleInterval - ($sw.Elapsed.TotalSeconds - $t0)
        $left = $end - $sw.Elapsed.TotalSeconds
        $wait = [math]::Min($wait, $left)
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
    }
}

# ----------------------------------------------------------------- composição do teste
switch ($Test) {
    'redis'    { $nRedis = $Containers;                    $nSb = 0 }
    'sysbench' { $nRedis = 0;                              $nSb = $Containers }
    'mixed'    { $nRedis = [int][math]::Floor($Containers / 2); $nSb = $Containers - $nRedis }
}
$redisLimitMB = [int]($RedisMB * 2 + 64)     # limite de cgroup por container (evita runaway)
$sbLimitMB    = [int]($SysbenchMB + 128)
$sbTime       = $TotalSeconds                # sysbench roda até o teardown (nunca termina sozinho antes)

if ($nSb -gt 0 -and ($SysbenchMB -lt 1 -or (($SysbenchMB -band ($SysbenchMB - 1)) -ne 0))) {
    throw "-SysbenchMB=$SysbenchMB inválido: o sysbench só aceita tamanho de bloco em potência de 2 (64, 128, 256, 512). Use -SysbenchMB 256."
}

$names = New-Object System.Collections.Generic.List[string]

try {
    Write-Host "=== Teste: $Test | Backend: $Backend | Run: $Run ===" -ForegroundColor Cyan

    # ------------------------------------------------------------- pré-checagens
    $vmMemBytes = docker info --format '{{.MemTotal}}' 2>$null
    Test-Exit 'docker info (o Docker Desktop está aberto e em modo Linux containers?)'
    $kernel   = (docker info --format '{{.KernelVersion}}' 2>$null)
    $ncpu     = (docker info --format '{{.NCPU}}' 2>$null)
    $platform = (docker version --format '{{.Server.Platform.Name}}' 2>$null)
    $vmMemMB  = [math]::Round([double]$vmMemBytes / 1MB)

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrator')
    if (-not $isAdmin) { Write-Warning 'PowerShell sem privilégio de administrador: o processo vmmem pode não ser lido. Recomendado rodar como Administrador.' }

    # Heurística (não é prova): kernel do WSL2 contém "WSL2" no nome
    if ($Backend -eq 'WSL2' -and $kernel -notmatch 'WSL2')      { Write-Warning "Você disse WSL2, mas o kernel é '$kernel'. Confira Settings > General." }
    if ($Backend -eq 'DockerVMM' -and $kernel -match 'WSL2')    { Write-Warning "Você disse DockerVMM, mas o kernel parece WSL2 ('$kernel'). Confira Settings > General." }

    $expectedMB = $nRedis * ($RedisMB * 1.4 + 15) + $nSb * ($SysbenchMB + 10)
    if ($expectedMB -gt 0.85 * $vmMemMB) {
        Write-Warning ("Pico estimado (~{0:N0} MB) está perto/acima da RAM da VM ({1:N0} MB). Aumente a RAM da VM ou reduza -RedisMB/-SysbenchMB." -f $expectedMB, $vmMemMB)
    }

    if ($nSb -gt 0 -and ($nSb * $SysbenchCpus) -gt (0.85 * [double]$ncpu)) {
        Write-Warning ("Sysbench pedirá até {0} CPUs e a VM tem {1}: o Docker pode ficar lento. Reduza -SysbenchCpus." -f ($nSb * $SysbenchCpus), $ncpu)
    }

    $wslcfg = ''
    $cfgPath = Join-Path $env:USERPROFILE '.wslconfig'
    if (Test-Path $cfgPath) { $wslcfg = (Get-Content $cfgPath -Raw) -replace "\r?\n", ' | ' }
    $wslver = ''
    try { $wslver = ((wsl.exe --version 2>$null) -join ' ') -replace "`0", '' } catch { }

    Save-Event 'META_HOST'    "host_total_mb=$hostTotalMB; admin=$isAdmin"
    Save-Event 'META_DOCKER'  "platform=$platform; kernel=$kernel; vm_mem_mb=$vmMemMB; vm_cpus=$ncpu"
    Save-Event 'META_WSL'     "wsl_version=$wslver; wslconfig=$wslcfg"
    Save-Event 'META_PARAMS'  "containers=$Containers (redis=$nRedis, sysbench=$nSb); redis_mb=$RedisMB; sysbench_mb=$SysbenchMB; sysbench_cpus=$SysbenchCpus; total=${TotalSeconds}s; baseline=${BaselineSeconds}s; load=${LoadSeconds}s; recovery=resto; interval=${SampleInterval}s; pattern=$ProcessPattern"

    # ------------------------------------------------------------- limpeza e imagens
    $old = docker ps -aq --filter "name=^bench_" 2>$null
    if ($old) { docker rm -f -v $old | Out-Null; Save-Event 'CLEANUP' 'containers bench_* antigos removidos' }
    $others = @(docker ps -q 2>$null)
    if ($others.Count -gt 0) { Write-Warning "Há $($others.Count) container(s) não relacionados ao teste rodando. Isso contamina a medição." }

    docker pull alpine:3.20 | Out-Null; Test-Exit 'pull alpine'
    if ($nRedis -gt 0) { docker pull $RedisImage | Out-Null; Test-Exit 'pull redis' }
    if ($nSb -gt 0) {
        $dir = Join-Path $PSScriptRoot 'build\sysbench'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -Path (Join-Path $dir 'Dockerfile') -Value "FROM alpine:3.20`nRUN apk add --no-cache sysbench" -Encoding ASCII
        docker build -q -t $SysbenchImage $dir | Out-Null; Test-Exit 'build sysbench'
    }
    Save-Event 'IMAGES_READY' "redis=$RedisImage; sysbench=$SysbenchImage (alpine:3.20 + apk sysbench)"

    # Validação rápida: o sysbench precisa rodar de verdade por ~5 s com os parâmetros do teste
    if ($nSb -gt 0) {
        Write-Host 'Validando o comando do sysbench (5 s)...' -ForegroundColor Yellow
        $sbSw = [System.Diagnostics.Stopwatch]::StartNew()
        $sanity = docker run --rm --memory "${sbLimitMB}m" --memory-swap "${sbLimitMB}m" --cpus "$SysbenchCpus" $SysbenchImage `
            sysbench memory --threads=1 "--memory-block-size=${SysbenchMB}M" "--memory-total-size=100T" `
            --memory-oper=write --memory-access-mode=seq --time=5 run 2>&1 | ForEach-Object { "$_" }
        $sanityCode = $LASTEXITCODE
        $sbSw.Stop()
        $sanityDur = [math]::Round($sbSw.Elapsed.TotalSeconds, 1)
        $tail = (($sanity | Select-Object -Last 12) -join ' | ')
        Save-Event 'SYSBENCH_SANITY' "exit=$sanityCode; duracao=${sanityDur}s; saida: $tail"
        if ($sanityCode -ne 0 -or $sanityDur -lt 4) {
            Write-Host ($sanity -join "`n") -ForegroundColor Red
            throw 'O sysbench terminou com erro ou cedo demais na validação de 5 s (saída acima). Corrija antes de rodar o teste.'
        }
    }

    # Container monitor (fora dos N de carga): serve só para ler /proc/meminfo da VM
    docker run -d --name $MonitorName --memory 32m alpine:3.20 sleep infinity | Out-Null
    Test-Exit 'start monitor'
    Save-Event 'MONITOR_STARTED' $MonitorName

    # ------------------------------------------------------------- 1) BASELINE
    if ($TotalSeconds -lt ($BaselineSeconds + $LoadSeconds + 90)) {
        throw "TotalSeconds ($TotalSeconds) é pequeno demais para baseline + load + pelo menos 90 s de recuperação."
    }
    $sw.Restart()    # o relógio dos 10 min começa aqui (pull/build já terminaram)
    Enter-Phase 'baseline'
    Invoke-SampleLoop $BaselineSeconds

    # ------------------------------------------------------------- 2) LOAD
    Enter-Phase 'load'
    $loadStart = $sw.Elapsed.TotalSeconds

    $redisNames = @()
    for ($i = 1; $i -le $nRedis; $i++) {
        $n = "bench_redis_$i"
        docker run -d --name $n --memory "${redisLimitMB}m" --memory-swap "${redisLimitMB}m" $RedisImage `
            sh -c "exec redis-server --save '' --appendonly no" | Out-Null
        Test-Exit "start $n"
        $names.Add($n); $redisNames += $n
        Save-Sample
    }
    if ($nRedis -gt 0) {
        Save-Event 'REDIS_STARTED' "$nRedis containers, limite ${redisLimitMB}MB cada, sem persistência (RDB/AOF desligados)"
        foreach ($n in $redisNames) {
            for ($t = 0; $t -lt 40; $t++) {
                $p = docker exec $n redis-cli ping 2>$null
                if ($p -eq 'PONG') { break }
                Start-Sleep -Milliseconds 500
            }
        }
        $keys = $RedisMB * 1024     # valores de 1 KB => ~RedisMB de dados por container
        foreach ($n in $redisNames) {
            docker exec -d $n redis-benchmark -q -t set -n $keys -r 1000000000 -d 1024 -P 16 -c 10 | Out-Null
        }
        Save-Event 'REDIS_FILL_STARTED' "redis-benchmark SET n=$keys, valor=1024B em cada container"
    }

    # Sobe os sysbench em sequência SEM amostrar entre um e outro (docker exec fica lento com a VM saturada)
    $launchSw = [System.Diagnostics.Stopwatch]::StartNew()
    $maxRun = 0.0
    for ($i = 1; $i -le $nSb; $i++) {
        $n = "bench_sb_$i"
        $one = [System.Diagnostics.Stopwatch]::StartNew()
        docker run -d --name $n --memory "${sbLimitMB}m" --memory-swap "${sbLimitMB}m" --cpus "$SysbenchCpus" $SysbenchImage `
            sysbench memory --threads=1 "--memory-block-size=${SysbenchMB}M" "--memory-total-size=100T" `
            --memory-oper=write --memory-access-mode=seq "--time=$sbTime" run | Out-Null
        Test-Exit "start $n"
        $one.Stop()
        if ($one.Elapsed.TotalSeconds -gt $maxRun) { $maxRun = $one.Elapsed.TotalSeconds }
        $names.Add($n)
    }
    $launchSw.Stop()
    if ($nSb -gt 0) {
        Save-Event 'SYSBENCH_LAUNCH' ("total={0}s; maior_docker_run={1}s" -f [math]::Round($launchSw.Elapsed.TotalSeconds,1), [math]::Round($maxRun,1))
        if ($launchSw.Elapsed.TotalSeconds -gt 60) { Write-Warning 'Subir os sysbench demorou mais de 60 s: a rampa de carga ficou lenta (anote isso no relatório).' }
        Save-Sample
        Save-Event 'SYSBENCH_STARTED' "$nSb containers, 'sysbench memory' bloco=${SysbenchMB}MB, limite ${sbLimitMB}MB e ${SysbenchCpus} CPU cada"
        Invoke-SampleLoop 10
        $sbNames = @($names | Where-Object { $_ -like 'bench_sb_*' })
        $alive   = @(docker ps --format '{{.Names}}' --filter "name=^bench_sb_" 2>$null)
        $dead    = @($sbNames | Where-Object { $alive -notcontains $_ })
        if ($dead.Count -gt 0) {
            $d    = $dead[0]
            $code = docker inspect -f '{{.State.ExitCode}}' $d 2>$null
            $log  = (docker logs --tail 15 $d 2>&1 | ForEach-Object { "$_" }) -join ' | '
            Save-Event 'SYSBENCH_FAILED' "$($dead.Count)/$nSb pararam; exemplo: $d exit=$code; log: $log"
            throw "$($dead.Count) container(s) sysbench não estavam rodando 10 s após a partida. Este teste é inválido (veja o evento SYSBENCH_FAILED)."
        }
        Save-Event 'CHECK_SYSBENCH_ALIVE_10S' "$nSb/$nSb"
    }

    $remaining = $LoadSeconds - ($sw.Elapsed.TotalSeconds - $loadStart)
    if ($remaining -gt 0) { Invoke-SampleLoop ([int][math]::Ceiling($remaining)) }

    # Validações ao fim da carga (para provar que a carga realmente existiu)
    $running = @(docker ps -q --filter "name=^bench_(redis|sb)_" 2>$null).Count
    Save-Event 'CHECK_CONTAINERS_RUNNING' "$running/$Containers"
    $oom = @(docker inspect -f '{{.Name}} {{.State.OOMKilled}}' $names.ToArray() 2>$null | Where-Object { $_ -match 'true' -or $_ -match 'True' }).Count
    Save-Event 'CHECK_OOM_KILLED' "$oom"
    if ($nRedis -gt 0) {
        $sum = 0.0
        foreach ($n in $redisNames) {
            $m = docker exec $n redis-cli info memory 2>$null | Select-String '^used_memory:(\d+)'
            if ($m) { $sum += [double]$m.Matches[0].Groups[1].Value }
        }
        Save-Event 'CHECK_REDIS_USED_MB_TOTAL' ([math]::Round($sum / 1MB, 1))
    }

    # ------------------------------------------------------------- 3) TEARDOWN
    Enter-Phase 'teardown'
    Save-Sample
    docker rm -f -v $names.ToArray() | Out-Null
    Test-Exit 'remove containers'
    $names.Clear()
    Save-Event 'CONTAINERS_REMOVED' "$Containers containers de carga removidos (monitor mantido)"
    Save-Sample

    # ------------------------------------------------------------- 4) RECOVERY
    Enter-Phase 'recovery'
    $recoverySeconds = [int][math]::Floor($TotalSeconds - $sw.Elapsed.TotalSeconds)
    if ($recoverySeconds -lt 90) { Write-Warning "Sobraram só $recoverySeconds s para a recuperação (a carga/teardown demorou). Considere reduzir -LoadSeconds." }
    Save-Event 'RECOVERY_WINDOW' "${recoverySeconds}s (até completar ${TotalSeconds}s totais)"
    if ($recoverySeconds -gt 0) { Invoke-SampleLoop $recoverySeconds }

    Enter-Phase 'done'
    Save-Event 'FINISHED' "duração total $([math]::Round($sw.Elapsed.TotalMinutes,1)) min"
}
finally {
    Write-Host 'Limpando containers do teste...' -ForegroundColor Yellow
    $left = docker ps -aq --filter "name=^bench_" 2>$null
    if ($left) { docker rm -f -v $left | Out-Null }
}

Write-Host ''
Write-Host "CSV de amostras: $SamplesCsv" -ForegroundColor Green
Write-Host "CSV de eventos : $EventsCsv"  -ForegroundColor Green
