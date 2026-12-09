#requires -Version 7
<#
.SYNOPSIS
    Наблюдение силами самой службы: сессия NAS при старте экземпляра заводит сторожа и
    держит его своим циклом, без клиента и без задач планировщика.

.DESCRIPTION
    Точка входа - StartAtServerStart в кодюните задачи. Зовёт её не человек и не прогон, а
    служба, и потому проверяется она ТОЛЬКО настоящим стартом службы: ключи NAS ставятся в
    конфигурацию экземпляра, экземпляр перезапускается, и всё дальнейшее прогон узнаёт из
    базы и из журнала событий Windows. Кодюнит задачи прогон зовёт сам только там, где его
    позвал бы человек: "завести" и "остановить" с кнопки.

    Сцены, и каждая - про отдельное обещание:
      1. сторож, остановленный вручную, старт службы НЕ поднимает: "стоп" переживает
         перезапуск, даже нажатый до первого завода;
      2. сторожа, остановленного в версии без отметки остановки, служба тоже не поднимает:
         его выдаёт след прежней жизни - поколение;
      3. ни разу не заведённого сторожа (первая выкладка) служба заводит сама, имя
         сервера SQL берёт из аргумента, пока в настройке пусто, и наблюдает сессией NAS:
         проходы идут без единой задачи в планировщике, а здоровье цепочки - "идёт";
      4. "завести" с кнопки поверх сессии NAS переводит наблюдение на задачу: цикл NAS
         кончается сам, наблюдатель остаётся один;
      5. задача, проснувшаяся при живой сессии NAS, уступает ей. Так выглядит задача,
         заведённая кнопкой в ДРУГОЙ компании: старт службы снимает задачи только своей
         компании, а строка состояния общая на базу. Вторую компанию прогон не заводит -
         он ставит строке состояния ровно то, что оставил бы завод сессии NAS (признак
         сессии NAS и новое поколение), и смотрит, что сделает живая задача;
      5б. то же после завода КНОПКОЙ в другой компании, когда признака сессии NAS уже нет:
         поколение новое, а активной названа задача той компании. Её строка ставится в
         очередь неготовой - исполнять её планировщик не станет;
      5в. задача своей компании, оставшаяся от прежнего завода: снять её завод не мог,
         потому что она уже шла. Активной названа другая, ещё не наступившая задача;
      5г. две задачи своей компании, и срок активной наступил - для обеих она "может быть
         мной". Проход берёт одна: вторая, пришедшая, пока первая стоит в проходе,
         уступает по праву на проход. Вторую ставит мерный Codeunit 110235;
      5д. право на проход, взятое сеансом, которого уже нет (службу остановили посреди
         прохода), цепочку не держит: следующая задача берёт его заново;
      6. старт службы поверх живой цепочки задач забирает наблюдение назад: задача
         уступает, сессия NAS наблюдает одна, заполненное имя сервера аргумент не трогает;
      7. проходы сессии NAS падают один за другим (журнал держат замком дольше предела
         ожидания NAV), а сессия жива: здоровье цепочки посылает к сообщению сторожа, где
         названа ошибка, а не к перезапуску службы, и проходы возобновляются сами;
      8. "остановить" с кнопки ВО ВРЕМЯ прохода сессии NAS кончает её цикл, и слово
         "остановлен вручную" проход, дошедший до конца, не перетирает;
      9. с пустым аргументом служба метода не находит - поэтому аргумент обязателен.

    Конфигурация экземпляра возвращается БАЙТ В БАЙТ, с перезапуском: оставленный ключ NAS
    заводил бы сторожа при каждом старте стенда и сыграл бы в чужом прогоне.

.EXAMPLE
    pwsh scripts/Test-Nas.ps1
#>
[CmdletBinding()]
param(
    [string] $Server   = 'localhost',
    [string] $Database = $env:LW_DATABASE,
    [string] $Instance = $env:LW_INSTANCE,
    [string] $Company  = $env:LW_COMPANY,
    [int]    $TaskCodeunitId = 110232,
    [int]    $BenchCodeunitId = 110235,
    [switch] $StopInstance
)

$ErrorActionPreference = 'Stop'
$root   = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $root 'out'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

function Fail([string]$message) { Write-Host "ОТКАЗ: $message" -ForegroundColor Red; exit 1 }
if (-not $Database) { Fail 'не задано имя базы: переменная LW_DATABASE' }
if (-not $Instance) { Fail 'не задан экземпляр службы: переменная LW_INSTANCE' }
if (-not $Company)  { Fail 'не задана компания: переменная LW_COMPANY' }

$setup   = '[LockWatch Setup]'
$state   = '[LockWatch Watchdog]'
$episode = "[$Company`$LockWatch Episode]"
$tasks   = '[dbo].[Scheduled Task]'
$service = "MicrosoftDynamicsNavServer`$$Instance"
$entryMethod = 'StartAtServerStart'
# Аргумент, который сервером SQL не является заведомо: сцена 6 проверяет, что заполненное
# имя он не перетирает, и перетёртое было бы видно сразу - и в настройке, и в отказе прохода.
$bogusServer = 'LW-NOT-A-SERVER'

function QueryTimeoutSeconds { 120 }
function Invoke-Sql([string]$query) {
    # -b обязателен: без него sqlcmd возвращает ноль и на ошибке SQL. -w 500 - чтобы длинное
    # значение не пришло двумя строками.
    $answer = & sqlcmd -S $Server -d $Database -E -b -l 30 -t (QueryTimeoutSeconds) -w 500 -W -s '|' -h -1 -Q "SET NOCOUNT ON; $query" 2>&1
    if ($LASTEXITCODE -ne 0) { Fail "SQL не выполнился: $($answer -join ' ')" }
    return ,@($answer | Where-Object { $_ -and ($_ -notmatch '^\(') })
}
function Scalar([string]$query) {
    $rows = Invoke-Sql $query
    if ($rows.Count -eq 0) { return '' }
    return $rows[0].Trim()
}
function TaskCount  { [int](Scalar "SELECT COUNT(*) FROM $tasks WHERE [Run Codeunit] = $TaskCodeunitId AND [Company] = N'$Company';") }
function LastPass   { Scalar "SELECT ISNULL(CONVERT(varchar(30),[Last Pass At],121),'') FROM $state;" }
function Generation { [int](Scalar "SELECT ISNULL((SELECT [Watch Generation] FROM $state),0);") }
function ServerLoop { Scalar "SELECT CONVERT(varchar(2),[Server Loop]) FROM $state;" }
function Enabled    { Scalar "SELECT CONVERT(varchar(2),[Enabled]) FROM $setup;" }
function SqlServer  { Scalar "SELECT [SQL Server] FROM $setup;" }
function Said       { Scalar "SELECT [Watchdog Message] FROM $state;" }
function ActiveTask { Scalar "SELECT CONVERT(varchar(36),[Active Task ID]) FROM $state;" }
# Сколько секунд назад был последний ЗАКОНЧЕННЫЙ проход - по часам SQL: отметку прохода
# NAV хранит моментом по UTC.
function PassAgeSeconds { [int](Scalar "SELECT ISNULL(DATEDIFF(second,[Last Pass At],GETUTCDATE()),0) FROM $state;") }
# Порог тишины - то же правило, что у сторожа: двадцать периодов опроса, но не меньше минуты,
# и сверх того растяжка паузы после дорогого прохода и цена следующего прохода.
function SilenceSeconds {
    $period = [int](Scalar "SELECT [Poll Period (ms)] FROM $setup;")
    $last   = [int](Scalar "SELECT [Last Pass (ms)] FROM $state;")
    $ms = $period * 20
    if ($ms -lt 60000) { $ms = 60000 }
    $ms += [math]::Max($period, $last * 10) - $period + $last
    return [int][math]::Ceiling($ms / 1000)
}
# Задача, названная активной, стоит в очереди: звено цепочки закончилось целиком, и до
# следующего пробуждения - период. Правка строки состояния в эту паузу застаёт задачу спящей,
# а не посреди прохода, где её поймала бы другая проверка - смена поколения.
function Wait-Queued {
    $p0 = LastPass
    Wait-For { ((LastPass) -ne $p0) -and ([int](Scalar "SELECT COUNT(*) FROM $tasks t JOIN $state s ON t.[ID] = s.[Active Task ID] WHERE t.[Company] = N'$Company';") -eq 1) } 60
}
# Неготовую задачу планировщик не исполняет: строка в очереди есть, а запуска не будет.
# Так прогон ставит "чужую" активную задачу - другой компании или ещё не наступившую.
$parked = @()
function New-ParkedTask([string]$company) {
    $id = [guid]::NewGuid().ToString()
    Invoke-Sql ("INSERT INTO $tasks ([ID],[User ID],[User Name],[User Language ID],[User Format ID],[User Time Zone]," +
        "[User App ID],[Company],[Is Ready],[Not Before],[Run Codeunit],[Failure Codeunit],[Record]) VALUES ('$id'," +
        "'00000000-0000-0000-0000-000000000000',N'',0,0,N'',N'',N'$company',0,DATEADD(minute,60,GETUTCDATE()),$TaskCodeunitId,0,0x);") | Out-Null
    $script:parked += $id
    return $id
}
function LiveTaskCount([string]$parkedId) {
    [int](Scalar "SELECT COUNT(*) FROM $tasks WHERE [Run Codeunit] = $TaskCodeunitId AND [Company] = N'$Company' AND [ID] <> '$parkedId';")
}

$passed = 0; $total = 0; $report = @()
function Check([string]$what, [bool]$ok, [string]$detail) {
    $script:total++
    if ($ok) { $script:passed++; $verdict = 'пройдено' } else { $verdict = 'ПРОВАЛ  ' }
    $script:report += "$verdict $what"
    $script:report += "         $detail"
}
function Wait-For([scriptblock]$condition, [int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        if (& $condition) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}
# Два прохода подряд - это "проходы идут", а не "один случайно успел".
function Wait-TwoPasses {
    $p0 = LastPass
    if (-not (Wait-For { (LastPass) -ne $p0 } 60)) { return "[$p0] стоит" }
    $p1 = LastPass
    if (-not (Wait-For { (LastPass) -ne $p1 } 60)) { return "[$p0] -> [$p1] и стоит" }
    return ''
}

$ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$navImport = "Import-Module 'C:\Program Files\Microsoft Dynamics NAV\110\Service\NavAdminTool.ps1' -DisableNameChecking -WarningAction SilentlyContinue | Out-Null"
function Write-Ps51([string]$path, [string]$body) {
    [IO.File]::WriteAllText($path, (($body -replace "`r`n", "`n") -replace "`n", "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
}
$probeFile = Join-Path $outDir 'nas-wait-nav.ps1'
Write-Ps51 $probeFile @"
$navImport
`$deadline = (Get-Date).AddMinutes(6)
while ((Get-Date) -lt `$deadline) {
    try { Get-NAVServerSession -ServerInstance $Instance -ErrorAction Stop | Out-Null; exit 0 } catch { Start-Sleep -Seconds 5 }
}
exit 1
"@
function Invoke-Method([string]$method, [int]$codeunit = $TaskCodeunitId) {
    $file = Join-Path $outDir "nas-invoke-$method.ps1"
    Write-Ps51 $file @"
`$ErrorActionPreference = 'Stop'
$navImport
Invoke-NAVCodeunit -ServerInstance $Instance -CompanyName '$Company' -CodeunitId $codeunit -MethodName $method -ErrorAction Stop
"@
    $log = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $file 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { Fail "$method не отработал:`n$log" }
    # Слово инструмента приходит через MESSAGE, а командлет отдаёт его предупреждением.
    $log = ($log -replace '\s+', ' ').Trim()
    return (($log -replace '^.*Microsoft\.Dynamics\.Nav\.Apps\.Management\s*', '') -replace '^WARNING: ', '').Trim()
}
# Подготовленный вызов - для остановки ВО ВРЕМЯ прохода. Поднять модуль NAV стоит
# несколько секунд, а окно живёт меньше десяти: столько проход держится на замке, а потом
# срывается по пределу ожидания NAV. Поэтому процесс поднимается заранее и ждёт знака файлом.
$stopProc = $null
$twinProc = $null
function Start-Prepared([string]$tag, [string]$method, [int]$codeunit = $TaskCodeunitId) {
    $ready   = Join-Path $outDir "nas-$tag.ready"
    $trigger = Join-Path $outDir "nas-$tag.trigger"
    $done    = Join-Path $outDir "nas-$tag.done"
    foreach ($f in @($ready, $trigger, $done)) { if (Test-Path $f) { Remove-Item $f -Force } }
    $file = Join-Path $outDir "nas-$tag.ps1"
    Write-Ps51 $file @"
$navImport
Set-Content -Path '$ready' -Value 'ready'
while (-not (Test-Path '$trigger')) { Start-Sleep -Milliseconds 50 }
try {
    Invoke-NAVCodeunit -ServerInstance $Instance -CompanyName '$Company' -CodeunitId $codeunit -MethodName $method -ErrorAction Stop
    Set-Content -Path '$done' -Value 'ok'
} catch { Set-Content -Path '$done' -Value `$_.Exception.Message }
"@
    $proc = Start-Process -FilePath $ps51 -PassThru -WindowStyle Hidden `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $file)
    if (-not (Wait-For { Test-Path $ready } 90)) { Fail "подготовленный вызов $method не поднял модуль NAV" }
    [PSCustomObject]@{ Process = $proc; Trigger = $trigger; Done = $done; Method = $method }
}
function Invoke-Prepared($prepared, [int]$seconds) {
    Set-Content -Path $prepared.Trigger -Value 'go'
    if (-not (Wait-For { Test-Path $prepared.Done } $seconds)) { return 'не ответил' }
    return (Get-Content $prepared.Done -Raw).Trim()
}

# Замок на ЖУРНАЛЕ: проход читает и пишет его каждым разом, а завод и остановка к нему не
# обращаются вовсе. Держатель живёт отдельным sqlcmd и снимается, когда опыт кончен.
$cover = $null
function Start-Sqlcmd([string]$name, [string]$sql) {
    $file = Join-Path $outDir $name
    [IO.File]::WriteAllText($file, (($sql -replace "`r`n", "`n") -replace "`n", "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    Start-Process -FilePath 'sqlcmd' -PassThru -WindowStyle Hidden -ArgumentList @(
        '-S', $Server, '-d', $Database, '-E', '-b', '-l', '30', '-i', $file
    )
}
function Stop-Sqlcmd($process) {
    if ($process -and -not $process.HasExited) { $process.Kill(); $process.WaitForExit(10000) | Out-Null }
}
function Journal-Hold([string]$delay) {
    "SET LOCK_TIMEOUT -1`nBEGIN TRAN`nDELETE FROM $episode WITH (TABLOCKX)`nWAITFOR DELAY '$delay'`nROLLBACK`n"
}
# Ждём ФАКТА - что проход сессии NAS и вправду встал на журнале.
$stuckSql = @"
SELECT TOP 1 CONVERT(varchar(11),l.request_session_id)
FROM sys.dm_tran_locks l JOIN sys.dm_exec_sessions s ON s.session_id = l.request_session_id
WHERE l.request_status = 'WAIT'
  AND l.resource_associated_entity_id IN (
        SELECT OBJECT_ID(N'$episode')
        UNION ALL SELECT p.hobt_id FROM sys.partitions p WHERE p.object_id = OBJECT_ID(N'$episode'))
  AND s.program_name LIKE 'Microsoft Dynamics NAV%';
"@
function Wait-PassStuck([int]$seconds) { Wait-For { '' -ne (Scalar $stuckSql) } $seconds }

# Файл конфигурации берётся у САМОЙ службы, по пути её исполняемого файла: экземпляров на
# машине бывает несколько, и правка чужого конфига была бы молчаливой порчей стенда.
$exePath = (Get-CimInstance Win32_Service -Filter "Name='$service'").PathName
if (-not $exePath) { Fail "службы $service нет" }
$exeDir = Split-Path -Parent (($exePath -replace '^"([^"]+)".*$', '$1') -replace '^(\S+\.exe).*$', '$1')
$configFile = Join-Path $exeDir "Instances\$Instance\CustomSettings.config"
if (-not (Test-Path $configFile)) { Fail "конфигурации экземпляра нет по пути $configFile" }
$configWas = [IO.File]::ReadAllBytes($configFile)

function Set-Nas([string]$codeunit, [string]$method, [string]$argument) {
    [xml]$x = [Text.Encoding]::UTF8.GetString($configWas)
    $keys = [ordered]@{
        NASServicesStartupCodeunit = $codeunit
        NASServicesStartupMethod   = $method
        NASServicesStartupArgument = $argument
    }
    foreach ($k in $keys.Keys) {
        $node = $x.appSettings.add | Where-Object { $_.key -eq $k }
        if (-not $node) { Fail "в конфигурации экземпляра нет ключа $k" }
        $node.value = $keys[$k]
    }
    $x.Save($configFile)
}
function Restart-Instance([string]$why) {
    Write-Host "  перезапускаю службу $Instance ($why)"
    $script:mark = Get-Date
    Restart-Service $service -Force -WarningAction SilentlyContinue
    & $ps51 -NoProfile -ExecutionPolicy Bypass -File $probeFile | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "экземпляр $Instance не ответил по порту управления" }
}
# Слова точки входа служба кладёт в журнал событий Windows: у сессии NAS нет экрана, и
# MESSAGE уходит туда. Ждём именно их, а не сна наугад: старт службы на полном наборе
# объектов то быстрый, то нет. Считаются слова от отметки - старта службы или нажатия.
function NasWords {
    ,@(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = $service; StartTime = $script:mark } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'LockWatch: ' } | Sort-Object TimeCreated |
        ForEach-Object { ((($_.Message -split 'LockWatch: ', 2)[1] -split '\r?\n')[0] -replace '</ii>\s*$', '').Trim() })
}
# Отказ NAS - тоже ответ, и называть его надо: метод не нашёлся, упал или повторяется.
# Берётся строка без личных данных - в ней платформа и называет причину.
function NasFailures {
    ,@(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = $service; StartTime = $script:mark; Level = 2 } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'Application Server' } |
        ForEach-Object { if ($_.Message -match 'MessageWithoutPrivateInformation:\s*([^\r\n]+)') { $Matches[1].Trim() } else { ($_.Message -replace '\s+', ' ').Substring(0, 200) } })
}
function Wait-NasWord([string]$scene, [string]$pattern) {
    if (-not (Wait-For { @((NasWords) | Where-Object { $_ -match $pattern }).Count -gt 0 } 90)) {
        Fail ("$scene - нужного слова служба не сказала за 90 с. Сказала: [" + ((NasWords) -join ' / ') +
              ']; отказы NAS: ' + $(if ((NasFailures).Count) { (NasFailures) -join ' || ' } else { 'нет' }))
    }
    return @((NasWords) | Where-Object { $_ -match $pattern })[0]
}

$stoppedWord = 'stopped by hand|остановлен вручную'
$startedWord = 'armed by the server instance start|заведён стартом службы'
$loopEndWord = 'NAS session stops watching|Сессия NAS заканчивает наблюдение'
$quietWord   = 'the chain goes|цепочка идёт'
$passWord    = 'Pass went through|Проход прошёл'
$yieldWord   = 'this task gives way to it|эта задача уступает ей'
$yieldActiveWord = 'kept by another scheduled task|Наблюдение ведёт другая задача планировщика'
$yieldTurnWord = 'already been taken by another scheduled task|уже взяла другая задача планировщика'
$serverFailWord = 'picked up by the NAS session|подхвачен сессией NAS'
$failedPassHint = 'Watchdog Message names a failed pass|"Сообщение сторожа" называет упавший проход'
$serverWas = ''
$cleanupFail = @()
$mark = Get-Date

try {
    Write-Host 'Подготовка стенда'
    if ((Get-Service $service).Status -ne 'Running') { Start-Service $service }
    & $ps51 -NoProfile -ExecutionPolicy Bypass -File $probeFile | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "экземпляр $Instance не ответил по порту управления" }
    $serverWas = SqlServer
    if (-not $serverWas) { Fail 'в настройке не заполнен сервер SQL - сценам нечего возвращать' }
    # Арендатор с неснятой синхронизацией схемы задач планировщика не исполняет ВОВСЕ: каждая
    # падает "арендатор недоступен" и повторяется раз в две минуты, а клиент и командлеты
    # при этом работают (FINDINGS, раздел 107). Сцены 4-6 тогда краснели бы по вине стенда.
    $tenantFile = Join-Path $outDir 'nas-tenant.ps1'
    Write-Ps51 $tenantFile @"
$navImport
(Get-NAVTenant -ServerInstance $Instance).State
"@
    $tenantState = ((& $ps51 -NoProfile -ExecutionPolicy Bypass -File $tenantFile 2>&1 | Out-String).Trim() -split '\r?\n')[-1].Trim()
    if ($tenantState -ne 'Operational') {
        Fail "арендатор экземпляра $Instance в состоянии $tenantState, задачи планировщика не исполнятся - сначала Sync-NAVTenant"
    }
    # Сессия NAS работает в компании ServicesDefaultCompany, и замок на журнал сцены 7 и 8
    # ставят в журнале ЭТОЙ компании. Другая компания по умолчанию - и проход сессии NAS на
    # замок не встал бы: сцены краснели бы по вине стенда.
    $defaultCompany = (([xml][Text.Encoding]::UTF8.GetString($configWas)).appSettings.add | Where-Object { $_.key -eq 'ServicesDefaultCompany' }).value
    if ($defaultCompany -ne $Company) {
        Fail "компания сессии NAS (ServicesDefaultCompany) - [$defaultCompany], а прогон смотрит в [$Company]"
    }

    Write-Host 'Сцена 1: остановленного до первого завода старт службы не поднимает'
    # Строка состояния удаляется - сторож нетронутый, как после первой выкладки, - и
    # останавливается кнопкой, ни разу не заведённый. Выключатель снят и у первой выкладки,
    # отличает их только отметка ручной остановки.
    Invoke-Method 'StopWatch' | Out-Null
    if (-not (Wait-For { (TaskCount) -eq 0 } 30)) { Fail 'задачи после остановки не снялись' }
    Invoke-Sql "DELETE FROM $state;" | Out-Null
    Invoke-Method 'StopWatch' | Out-Null
    Set-Nas "$TaskCodeunitId" $entryMethod $Server
    Restart-Instance 'NAS при старте'
    $word = Wait-NasWord 'сцена 1' $stoppedWord
    Start-Sleep -Seconds 5
    Check 'старт службы не поднимает сторожа, остановленного вручную до первого завода' `
        (((TaskCount) -eq 0) -and ((Enabled) -eq '0') -and ((Generation) -eq 0) -and ((ServerLoop) -ne '1')) `
        "служба сказала: $word; задач $(TaskCount), включён $(Enabled), поколение $(Generation), ведёт сессия NAS [$(ServerLoop)]"

    Write-Host 'Сцена 2: остановленного в прежней версии старт службы не поднимает'
    # Прежняя версия отметки остановки не знала: от неё остаются поколение и пустые
    # отметки. Слово тоже стирается - выдать сторожа должно одно поколение.
    Invoke-Sql "UPDATE $state SET [Stopped At] = '1753-01-01', [Armed At] = '1753-01-01', [Last Pass At] = '1753-01-01', [Watchdog Message] = N'', [Watch Generation] = 7;" | Out-Null
    Restart-Instance 'сторож, остановленный в прежней версии'
    $word = Wait-NasWord 'сцена 2' $stoppedWord
    Start-Sleep -Seconds 5
    Check 'сторожа, остановленного в версии без отметки остановки, старт службы не поднимает' `
        (((TaskCount) -eq 0) -and ((Enabled) -eq '0') -and ((Generation) -eq 7) -and ((ServerLoop) -ne '1')) `
        "служба сказала: $word; задач $(TaskCount), включён $(Enabled), поколение 7 -> $(Generation)"

    Write-Host 'Сцена 3: первую выкладку служба заводит сама и наблюдает сессией NAS'
    # Первая выкладка - это строки состояния нет вовсе и сервер SQL пуст.
    Invoke-Sql "DELETE FROM $state; UPDATE $setup SET [SQL Server] = N'';" | Out-Null
    Restart-Instance 'первая выкладка, сервер SQL - аргументом'
    $word = Wait-NasWord 'сцена 3' $startedWord
    Check 'ни разу не заведённого сторожа служба заводит сама, сессией NAS' `
        (((Enabled) -eq '1') -and ((ServerLoop) -eq '1') -and ((TaskCount) -eq 0)) `
        "служба сказала: $word; включён $(Enabled), ведёт сессия NAS $(ServerLoop), задач $(TaskCount)"
    Check 'имя сервера SQL взято из аргумента службы, пока в настройке пусто' ((SqlServer) -eq $Server) `
        "в настройке [$(SqlServer)], аргумент [$Server]"
    $stuck = Wait-TwoPasses
    Check 'проходы идут сами, без клиента и без задачи в планировщике' `
        ((-not $stuck) -and ((Said) -match $passWord) -and ((TaskCount) -eq 0)) `
        "$(if ($stuck) { "проходы: $stuck" } else { 'два прохода подряд' }); задач $(TaskCount); сторож пишет: $(Said)"
    $health = Invoke-Method 'SayHealth'
    Check 'здоровье цепочки у сторожа сессии NAS - "идёт", без тревоги о задаче' ($health -match $quietWord) `
        "сторож отвечает: $health"

    Write-Host 'Сцена 4: "завести" с кнопки переводит наблюдение на задачу'
    $gen = Generation
    $script:mark = Get-Date
    Invoke-Method 'StartWatch' | Out-Null
    $word = Wait-NasWord 'сцена 4' $loopEndWord
    $stuck = Wait-TwoPasses
    Check 'цикл сессии NAS уступает задаче, наблюдатель один' `
        ((-not $stuck) -and ((TaskCount) -eq 1) -and ((ServerLoop) -eq '0') -and ((Generation) -eq ($gen + 1))) `
        "служба сказала: $word; задач $(TaskCount), ведёт сессия NAS $(ServerLoop), поколение $gen -> $(Generation); $(if ($stuck) { "проходы: $stuck" } else { 'проходы идут' })"

    Write-Host 'Сцена 5: задача, проснувшаяся при живой сессии NAS, уступает ей'
    # Строке состояния ставится то, что оставил бы завод сессии NAS из другой компании:
    # признак сессии NAS и новое поколение. Задачу этой компании он не снял бы - она живёт и
    # проснётся. На прежнем коде она принимала новое поколение за своё и перевзводилась.
    Invoke-Sql "UPDATE $state SET [Server Loop] = 1, [Watch Generation] = [Watch Generation] + 1;" | Out-Null
    $yielded = Wait-For { (TaskCount) -eq 0 } 30
    # Строка задачи уходит из очереди и тогда, когда задача только ИСПОЛНЯЕТСЯ: ответ -
    # отсутствие задачи и через несколько периодов.
    Start-Sleep -Seconds 10
    Check 'задача, проснувшаяся при сессии NAS (завод из другой компании), уступает и не перевзводится' `
        ($yielded -and ((TaskCount) -eq 0) -and ((Said) -match $yieldWord)) `
        "задач $(TaskCount) $(if ($yielded) { '- очередь опустела' } else { '- задача ЖИВЁТ' }); сторож пишет: $(Said)"

    Write-Host 'Сцена 5б: задача, проснувшаяся после завода кнопкой в другой компании, уступает'
    # Ровно случай из ревью: сессия NAS завела сторожа, потом кнопкой завели его в другой
    # компании - признак сессии NAS снят, поколение новое, активной названа задача ТОЙ
    # компании. Задачу этой компании тот завод не снял. Прочтя поколение, она приняла бы его
    # за своё; своя ли цепочка, она теперь узнаёт по активной задаче.
    Invoke-Method 'StartWatch' | Out-Null
    if (-not (Wait-Queued)) { Fail 'сцена 5б - после завода кнопкой цепочка задач не пошла' }
    $foreign = New-ParkedTask 'LW-OTHER-COMPANY'
    Invoke-Sql "UPDATE $state SET [Server Loop] = 0, [Watch Generation] = [Watch Generation] + 1, [Active Task ID] = '$foreign';" | Out-Null
    $yielded = Wait-For { (TaskCount) -eq 0 } 30
    Start-Sleep -Seconds 10
    Check 'задача, проснувшаяся после завода кнопкой в другой компании, уступает и не перевзводится' `
        ($yielded -and ((TaskCount) -eq 0) -and ((Said) -match $yieldActiveWord)) `
        "задач этой компании $(TaskCount) $(if ($yielded) { '- очередь опустела' } else { '- задача ЖИВЁТ' }); сторож пишет: $(Said)"
    Invoke-Sql "DELETE FROM $tasks WHERE [ID] = '$foreign';" | Out-Null

    Write-Host 'Сцена 5в: задача своей компании, оставшаяся от прежнего завода, уступает'
    # Завод снимает задачи своей компании, но ИДУЩУЮ снять не может: она доходит до конца.
    # Успей она прочесть поколение уже после завода - оно новое, и отличить его от своего ей
    # было бы нечем. Активной завод назвал свою задачу, и время той ещё не пришло.
    Invoke-Method 'StartWatch' | Out-Null
    if (-not (Wait-Queued)) { Fail 'сцена 5в - после завода кнопкой цепочка задач не пошла' }
    $later = New-ParkedTask $Company
    Invoke-Sql "UPDATE $state SET [Watch Generation] = [Watch Generation] + 1, [Active Task ID] = '$later';" | Out-Null
    $yielded = Wait-For { (LiveTaskCount $later) -eq 0 } 30
    Start-Sleep -Seconds 10
    Check 'задача своей компании, оставшаяся от прежнего завода, уступает назначенной и не перевзводится' `
        ($yielded -and ((LiveTaskCount $later) -eq 0) -and ((Said) -match $yieldActiveWord)) `
        "живых задач $(LiveTaskCount $later) $(if ($yielded) { '- осталась одна назначенная' } else { '- прежняя ЖИВЁТ' }); сторож пишет: $(Said)"
    Invoke-Sql "DELETE FROM $tasks WHERE [ID] = '$later';" | Out-Null

    # Сценам 5г, 5д и 6 нужна живая цепочка задач - заводим её снова кнопкой.
    Invoke-Method 'StartWatch' | Out-Null
    if (-not (Wait-Queued)) { Fail 'после завода кнопкой цепочка задач не пошла' }

    Write-Host 'Сцена 5г: из двух задач с наступившим сроком проход берёт одна'
    # Срок активной задачи наступил, и в очереди две задачи своей компании: для каждой
    # проверка активной задачи истинна, а замок строки состояния их только упорядочивает -
    # между проверкой и проходом стоит COMMIT. Первую держат в проходе замком на журнале, и
    # вторая приходит, пока та стоит: с одним поколением на двоих она пошла бы следом, и
    # цепочек стало бы две. Уступить она обязана именно по праву на проход - другое слово
    # значило бы, что первая уже перевзвелась и опыт поставлен не тот.
    $twinProc = Start-Prepared 'twin' 'QueueTwinTask' $BenchCodeunitId
    $cover = Start-Sqlcmd 'nas-journal-hold-twin.sql' (Journal-Hold '00:00:40')
    if (-not (Wait-PassStuck 60)) { Fail 'сцена 5г - проход задачи на журнале не встал за 60 с' }
    $holder = ActiveTask
    $twinSaid = Invoke-Prepared $twinProc 20
    $twinProc = $null
    if ($twinSaid -ne 'ok') { Fail "сцена 5г - вторая задача не поставилась: $twinSaid" }
    $yielded = Wait-For { (Said) -match $yieldTurnWord } 8
    $twinSaw = Said
    $firstHeld = ('' -ne (Scalar $stuckSql)) -and ((ActiveTask) -eq $holder)
    $queued = TaskCount
    Stop-Sqlcmd $cover
    $cover = $null
    $stuck = Wait-TwoPasses
    # Две живые цепочки держат в очереди по задаче почти всё время, одна - лишь на миг
    # перевзвода, когда строка прежнего звена ещё не ушла.
    $doubled = 0
    foreach ($i in 1..10) { if ((TaskCount) -gt 1) { $doubled++ }; Start-Sleep -Seconds 1 }
    Check 'из двух задач с наступившим сроком проход берёт одна, вторая уступает по праву на проход' `
        ($yielded -and $firstHeld -and ($queued -eq 1) -and (-not $stuck) -and ($doubled -le 1)) `
        ("сторож писал: $twinSaw; первая $(if ($firstHeld) { 'ещё стояла в проходе' } else { 'УЖЕ ушла из прохода' }), " +
         "задач в очереди $queued; после замка $(if ($stuck) { "проходы: $stuck" } else { 'проходы идут' }), две задачи в $doubled замерах из 10")

    Write-Host 'Сцена 5д: право на проход за сеансом, которого нет, цепочку не держит'
    # Службу остановили посреди прохода: право взято, а сеанса, взявшего его, больше нет, и
    # планировщик исполняет ту же задачу заново. Упрись она в занятое право - цепочка
    # кончилась бы молча. Право ставится за сеансом текущего экземпляра, которого в Active
    # Session нет, пока задача спит.
    if (-not (Wait-Queued)) { Fail 'сцена 5д - цепочка задач не стоит в очереди' }
    Invoke-Sql ("UPDATE $state SET [Turn Instance ID] = (SELECT MAX([Server Instance ID]) FROM [dbo].[Server Instance] " +
        "WHERE LOWER([Service Name]) = LOWER(N'$Instance')), [Turn Session ID] = 2147483647;") | Out-Null
    $stuck = Wait-TwoPasses
    Check 'право на проход за сеансом, которого уже нет, цепочку не держит' `
        ((-not $stuck) -and ((TaskCount) -eq 1) -and ((Said) -notmatch $yieldTurnWord)) `
        "$(if ($stuck) { "проходы: $stuck" } else { 'два прохода подряд' }); задач $(TaskCount); сторож пишет: $(Said)"

    Write-Host 'Сцена 6: старт службы забирает наблюдение у живой задачи'
    $gen = Generation
    Set-Nas "$TaskCodeunitId" $entryMethod $bogusServer
    Restart-Instance 'над живой задачей, аргумент - не сервер'
    $word = Wait-NasWord 'сцена 6' $startedWord
    # Задача, пережившая перезапуск, доходит до конца и не перевзводится: ждём, пока она
    # уйдёт из очереди, и только потом судим, кто наблюдает.
    $gone = Wait-For { (TaskCount) -eq 0 } 60
    $stuck = Wait-TwoPasses
    Check 'после старта службы наблюдает одна сессия NAS, задача уступила' `
        ($gone -and (-not $stuck) -and ((TaskCount) -eq 0) -and ((ServerLoop) -eq '1') -and ((Generation) -eq ($gen + 1))) `
        "служба сказала: $word; задач $(TaskCount), ведёт сессия NAS $(ServerLoop), поколение $gen -> $(Generation); $(if ($stuck) { "проходы: $stuck" } else { 'проходы идут' })"
    Check 'заполненное имя сервера SQL аргумент службы не перетирает' ((SqlServer) -eq $Server) `
        "в настройке [$(SqlServer)], аргумент [$bogusServer]"
    Check 'служба заводит один раз за старт и не повторяет точку входа' `
        ((@((NasWords) | Where-Object { $_ -match $startedWord }).Count -eq 1) -and ((NasFailures).Count -eq 0)) `
        "слова службы: [$((NasWords) -join ' / ')]; отказы NAS: [$((NasFailures) -join ' || ')]"

    Write-Host 'Сцена 7: проходы сессии NAS падают, а сессия жива'
    # Журнал держат дольше предела ожидания NAV: каждый проход срывается, сессия NAS
    # подхватывает отказ и пробует снова. Законченных проходов нет, и за порогом тишины
    # здоровье цепочки обязано сказать об этом - но послать к названной ошибке, а не
    # объявить сессию NAS мёртвой.
    $cover = Start-Sqlcmd 'nas-journal-hold-long.sql' (Journal-Hold '00:04:00')
    if (-not (Wait-PassStuck 60)) { Fail 'сцена 7 - проход сессии NAS на журнале не встал за 60 с' }
    $quietFor = (SilenceSeconds) + 5
    $silent = Wait-For { (PassAgeSeconds) -gt $quietFor } ($quietFor + 60)
    $health = Invoke-Method 'SayHealth'
    $failSaid = Said
    Stop-Sqlcmd $cover
    $cover = $null
    $stuck = Wait-TwoPasses
    Check 'проходы сессии NAS падают: здоровье цепочки посылает к ошибке в сообщении сторожа, проходы возобновляются' `
        ($silent -and ($health -match $failedPassHint) -and ($failSaid -match $serverFailWord) -and (-not $stuck) -and ((ServerLoop) -eq '1')) `
        "тишина $(if ($silent) { 'наступила' } else { 'НЕ наступила' }); здоровье: $health; сторож писал: $failSaid; после замка $(if ($stuck) { "проходы: $stuck" } else { 'проходы пошли' })"

    Write-Host 'Сцена 8: "остановить" во время прохода кончает цикл сессии NAS'
    # Проход держат замком на журнале, и остановка приходит, пока он стоит. Замок отпускается
    # сразу после неё - проход доходит до конца и пишет строку сторожа уже ПОСЛЕ слова
    # "остановлен вручную". Дошёл ли он, видно по отметке прохода.
    $stopProc = Start-Prepared 'stop' 'StopWatch'
    $script:mark = Get-Date
    $cover = Start-Sqlcmd 'nas-journal-hold.sql' (Journal-Hold '00:01:00')
    if (-not (Wait-PassStuck 60)) { Fail 'сцена 8 - проход сессии NAS на журнале не встал за 60 с' }
    # Отметка снимается, когда проход УЖЕ стоит: сдвинуть её после этого может только он сам.
    $before = LastPass
    $stopSaid = Invoke-Prepared $stopProc 20
    Stop-Sqlcmd $cover
    $cover = $null
    $stopProc = $null
    if ($stopSaid -ne 'ok') { Fail "подготовленная остановка не отработала: $stopSaid" }
    $word = Wait-NasWord 'сцена 8' $loopEndWord
    $after = LastPass
    Start-Sleep -Seconds 10
    Check 'остановка во время прохода: проход дописал свои числа, но не слово, циклов больше нет' `
        (($after -ne $before) -and ((LastPass) -eq $after) -and ((Enabled) -eq '0') -and ((Said) -match $stoppedWord) -and ((TaskCount) -eq 0)) `
        "служба сказала: $word; проход [$before] -> [$after] -> [$(LastPass)], включён $(Enabled), задач $(TaskCount), сторож пишет: $(Said)"

    Write-Host 'Сцена 9: пустой аргумент - служба метода не находит'
    # Это проверка платформы, а не инструмента, и держится она ради установки: инструкция
    # называет аргумент обязательным именно поэтому. Пустой аргумент NAS превращает в вызов
    # без параметров, и метода с одним параметром он не находит. Перестанет так быть -
    # краснеет здесь, и инструкцию надо поправить вслед.
    Set-Nas "$TaskCodeunitId" $entryMethod ''
    Restart-Instance 'пустой аргумент'
    $missing = Wait-For { @((NasFailures) | Where-Object { $_ -match "$entryMethod' not found" }).Count -gt 0 } 90
    Check 'с пустым аргументом служба метода не находит - аргумент обязателен' ($missing -and ((NasWords).Count -eq 0)) `
        "отказы NAS: [$((NasFailures) -join ' || ')]; слов службы $((NasWords).Count)"
}
finally {
    Write-Host 'Уборка'
    Stop-Sqlcmd $cover
    if ($stopProc -and -not $stopProc.Process.HasExited) { $stopProc.Process.Kill() }
    if ($twinProc -and -not $twinProc.Process.HasExited) { $twinProc.Process.Kill() }
    foreach ($id in $parked) {
        & sqlcmd -S $Server -d $Database -E -b -l 30 -h -1 -Q "SET NOCOUNT ON; DELETE FROM $tasks WHERE [ID] = '$id';" | Out-Null
        if ($LASTEXITCODE -ne 0) { $cleanupFail += "неготовая задача $id не удалилась" }
    }
    try { [IO.File]::WriteAllBytes($configFile, $configWas) } catch { $cleanupFail += "конфигурация не вернулась: $($_.Exception.Message)" }
    Restart-Instance 'конфигурация возвращена'
    Invoke-Method 'StopWatch' | Out-Null
    # Прогон кончается остановленным сторожем, как и прочие прогоны; сервер SQL - найденный.
    $back = "UPDATE $setup SET [Enabled] = 0"
    if ($serverWas) { $back += ", [SQL Server] = N'$($serverWas -replace "'", "''")'" }
    & sqlcmd -S $Server -d $Database -E -b -l 30 -t (QueryTimeoutSeconds) -h -1 -Q "SET NOCOUNT ON; $back; DELETE FROM $tasks WHERE [Run Codeunit] = $TaskCodeunitId AND [Company] = N'$Company';" | Out-Null
    if ($LASTEXITCODE -ne 0) { $cleanupFail += "уборка SQL отказала: sqlcmd вернул $LASTEXITCODE" }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($configFile)) -ne [Convert]::ToBase64String($configWas)) {
        $cleanupFail += 'конфигурация экземпляра отличается от найденной'
    }
    if ((TaskCount) -gt 0) { $cleanupFail += "задач сторожа осталось $(TaskCount)" }
    if ($serverWas -and ((SqlServer) -ne $serverWas)) { $cleanupFail += "сервер SQL в настройке [$(SqlServer)] вместо [$serverWas]" }
    if ($cleanupFail) {
        Write-Host ''
        Write-Host 'ВНИМАНИЕ: уборка за собой прошла не так, как задумано:' -ForegroundColor Yellow
        $cleanupFail | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
    }
    if ($StopInstance) { Stop-Service $service -Force }
}

Write-Host ''
Write-Host "пройдено $passed из $total"
Write-Host ''
$report | ForEach-Object { Write-Host $_ }
if ($passed -lt $total) { Fail 'наблюдение силами службы проверку не прошло' }
if ($cleanupFail) { Fail ("уборка за собой не обошлась:`n  " + ($cleanupFail -join "`n  ")) }
Write-Host 'Готово: служба заводит сторожа сама, наблюдает сессией NAS, уступает кнопкам и не двоится' -ForegroundColor Green
