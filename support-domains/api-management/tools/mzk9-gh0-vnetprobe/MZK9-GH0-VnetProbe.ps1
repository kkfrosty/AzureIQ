#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Offline')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Offline')][string]$SnapshotPath,
    [Parameter(Mandatory, ParameterSetName = 'Discovery')][switch]$Discover,
    [Parameter(Mandatory, ParameterSetName = 'Targets')][string[]]$ResourceId,
    [Parameter(Mandatory, ParameterSetName = 'Describe')][switch]$Describe,
    [Parameter(Mandatory, ParameterSetName = 'Preflight')][switch]$Preflight,
    [Parameter(ParameterSetName = 'Discovery')]
    [Parameter(ParameterSetName = 'Targets')][switch]$IncludeNamedValues,
    [string]$SupplementPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$workspaceRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..'))
$startedAt = [datetimeoffset]::UtcNow
$runId = 'RUN-' + [guid]::NewGuid().ToString('N').ToUpperInvariant()
$stage = 'initialization'
$mode = $PSCmdlet.ParameterSetName
$criteria = $null
$runDirectory = $null
$reportViewer = Join-Path $PSScriptRoot 'report.html'

function Digest {
    param([string]$Text)
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}

function Package-Digest {
    $files = @('MZK9-GH0-VnetProbe.ps1', 'Mzk9.Collector.psm1', 'Mzk9.Rules.psm1', 'criteria.json', 'report.html', 'serve_report.py',
        '..\vnet-check\ApimVnet.Collector.psm1', '..\vnet-check\ApimVnet.Rules.psm1')
    $manifest = @(
        foreach ($file in $files) {
            $text = (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot $file)).Replace("`r`n", "`n").Replace("`r", "`n")
            "$file`:$(Digest $text)"
        }
    ) -join "`n"
    return Digest $manifest
}

function Read-Input {
    param([string]$Path)
    $file = Get-Item -LiteralPath $Path
    if ($file -isnot [System.IO.FileInfo] -or $file.Length -gt 8MB) { throw 'INPUT_SIZE_OR_TYPE_NOT_ALLOWED' }
    try { return Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable -Depth 60 }
    catch { throw 'INVALID_INPUT_JSON' }
}

function Assert-PrivateDirectory {
    param([string]$Directory)
    $ignore = Join-Path $workspaceRoot '.gitignore'
    if (-not (Test-Path -LiteralPath $ignore -PathType Leaf) -or
        (Get-Content -Raw -LiteralPath $ignore) -notmatch '(?m)^/?\.azureiq/private-reports/\s*$') { throw 'PRIVATE_REPORT_NOT_IGNORED' }
    $ancestor = $Directory
    while ($ancestor) {
        if ((Test-Path -LiteralPath $ancestor) -and
            ((Get-Item -Force -LiteralPath $ancestor).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { throw 'PRIVATE_REPORT_REPARSE_POINT' }
        $ancestor = Split-Path -Parent $ancestor
    }
}

function Write-Record {
    param([string]$Status, [string]$Summary, [string[]]$References)
    $record = @{
        schemaVersion = 1; runId = $runId; changeId = $null; startedAt = $startedAt.ToString('o')
        completedAt = [datetimeoffset]::UtcNow.ToString('o'); intent = 'Read-only MZK9-GH0 APIM network-isolation component verification'
        route = @{ kind = $(if ($mode -in @('Discovery', 'Targets')) { 'arm-rest' } else { 'azureiq-cli' }); selector = 'apim.mzk9-gh0-vnetprobe'; operation = $mode; version = '0.1.0' }
        artifact = @{ id = 'apim.mzk9-gh0-vnetprobe'; version = '0.1.0'; sha256 = Digest ((Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'criteria.json')).Replace("`r`n", "`n").Replace("`r", "`n")) }
        authorization = @{ mode = 'read-only'; status = 'not-required'; manifestDigest = $null }
        scope = @{ reference = 'private-local'; environment = $(if ($mode -eq 'Offline') { 'offline-fixture' } else { 'configured' }) }
        inputs = @{ parametersDigest = 'sha256:' + (Digest (@{ mode = $mode; targets = $ResourceId; snapshotPath = $SnapshotPath; supplementPath = $SupplementPath; namedValues = [bool]$IncludeNamedValues } | ConvertTo-Json -Compress)); containsSecrets = $false }
        result = @{ status = $Status; summary = $Summary; created = 0; modified = 0; deleted = 0 }
        verification = @{ verdict = $(if ($Status -eq 'failed') { 'not-run' } else { 'inconclusive' }); evidenceRefs = @($References) }
        privacy = @{ secretsStored = $false; customerIdentifiersStored = $false; rawPayloadsStored = $false }
        learning = @{ candidateArtifacts = @('apim.mzk9-gh0-vnetprobe@0.1.0'); updateArtifacts = @(); incidentRecordRef = $null }
    }
    $record | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath (Join-Path $runDirectory 'execution-record.json') -Encoding utf8NoBOM
}

try {
    $criteria = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'criteria.json') | ConvertFrom-Json -AsHashtable
    if ($Describe) {
        @{
            tool = $criteria.displayName; version = $criteria.version; maturity = 'candidate'
            readOnly = $true; generatesTraffic = $false; readsPoliciesOrSecrets = $false; liveValidated = $false
            modes = @('-Describe', '-Preflight', '-Discover', '-ResourceId <exact ARM IDs>', '-SnapshotPath <synthetic/private input>')
            optionalEvidence = '-SupplementPath <limited trusted IP declarations, operator Service Health check, projected source-IP observations>'
            optionalNamedValues = '-IncludeNamedValues with -ResourceId or -Discover; private names, types and reported Key Vault access metadata, never values'
            scope = 'One exact subscription, tenant and CLI principal from ignored config/local.azureiq.json; no account switching or login'
            outputs = @('sanitized report.json', 'execution-record.json', 'private operator-report.json')
            reportViewer = $reportViewer
            historicalDisposition = 'Never established by this tool'
            exitCodes = @{ '0' = 'Metadata/preflight only'; '1' = 'Aborted'; '2' = 'Completed with scoped configuration findings'; '3' = 'Completed; no complete-isolation or historical verdict' }
        } | ConvertTo-Json -Depth 8
        exit 0
    }
    if ($Preflight) {
        Import-Module (Join-Path $PSScriptRoot '..\vnet-check\ApimVnet.Collector.psm1') -Force
        Test-ApimVnetReader -WorkspaceRoot $workspaceRoot | ConvertTo-Json
        exit 0
    }
    $stage = 'fingerprinting'
    $packageDigest = Package-Digest
    $stage = 'reading-evidence'
    if ($mode -eq 'Offline') { $snapshot = Read-Input $SnapshotPath }
    else {
        Import-Module (Join-Path $PSScriptRoot 'Mzk9.Collector.psm1') -Force
        $snapshot = Get-Mzk9Snapshot -WorkspaceRoot $workspaceRoot -ResourceId @($ResourceId | Where-Object { $null -ne $_ }) -IncludeNamedValues:$IncludeNamedValues
    }
    $supplement = if ($SupplementPath) { Read-Input $SupplementPath } else { $null }
    $stage = 'assessing'
    Import-Module (Join-Path $PSScriptRoot 'Mzk9.Rules.psm1') -Force
    $assessment = Invoke-Mzk9Assessment -Snapshot $snapshot -Supplement $supplement
    $report = $assessment.report
    $report.packageDigest = $packageDigest
    if ($mode -in @('Discovery', 'Targets')) {
        $report.assessmentMode = 'LiveReadOnly'
        $report.source = 'Scoped Azure CLI / ARM GET attempts; available observations and read failures are explicit. Not traffic or historical evidence.'
    }
    $stage = 'persisting'
    $runDirectory = Join-Path $workspaceRoot ".azureiq\runs\$runId"
    $privateDirectory = Join-Path $workspaceRoot ".azureiq\private-reports\api-management\mzk9-gh0-vnetprobe\$runId"
    Assert-PrivateDirectory $runDirectory
    Assert-PrivateDirectory $privateDirectory
    if ((Package-Digest) -ne $packageDigest) { throw 'TOOL_PACKAGE_CHANGED' }
    $null = New-Item -ItemType Directory -Path $runDirectory, $privateDirectory
    $reportPath = Join-Path $runDirectory 'report.json'
    $operatorPath = Join-Path $privateDirectory 'operator-report.json'
    $report | ConvertTo-Json -Depth 35 | Set-Content -LiteralPath $reportPath -Encoding utf8NoBOM
    @{ assessment = $report; privateDetails = $assessment.privateDetails } | ConvertTo-Json -Depth 35 |
        Set-Content -LiteralPath $operatorPath -Encoding utf8NoBOM
    Write-Record 'inconclusive' 'Completed read-only component assessment. Historical exposure and complete network isolation remain unverified.' @('report.json')
    @{
        Status = 'AssessmentCompleted'; RunId = $runId; Report = $reportPath; ReportViewer = $reportViewer; OperatorReport = $operatorPath
        AssessmentMode = $report.assessmentMode; PackageDigest = $packageDigest; Summary = $report.summary
        DiscoveryComplete = $report.discovery.complete; AssessedAllCandidates = $report.discovery.assessedAllCandidates
        HistoricalDisposition = 'Unknown'; CompleteIsolationVerdict = 'NotEstablished'
    } | ConvertTo-Json -Depth 8
    if ($report.summary.vnetClauseNotMet + $report.summary.nsgBoundaryNotMet + $report.summary.proxyBindingNotMet -gt 0) { exit 2 }
    exit 3
} catch {
    $safeCodes = @('PRIVATE_SCOPE_REQUIRED', 'EXACT_PRIVATE_SCOPE_REQUIRED', 'PRIVATE_SCOPE_CHANGED', 'SCOPE_MISMATCH',
        'PRINCIPAL_MISMATCH', 'EXCLUDED_SCOPE', 'CROSS_SUBSCRIPTION_READ_DENIED', 'RESOURCE_PATH_NOT_ALLOWED',
        'UNSUPPORTED_CLOUD_OR_ACCOUNT', 'AZURE_CLI_REQUIRED', 'ACCESS_DENIED', 'NOT_FOUND', 'THROTTLED',
        'CLI_READ_FAILED', 'CLI_READ_TIMEOUT', 'CLI_ARGUMENT_NOT_ALLOWED', 'INVALID_CLI_JSON', 'UNSUPPORTED_OR_BAD_REQUEST',
        'LOCATION_LIMIT_EXCEEDED', 'UNSUPPORTED_WORKSPACE_PROFILE', 'UNSUPPORTED_PRIVATE_PROFILE', 'INVALID_SERVICE_RESPONSE',
        'PRIVATE_REPORT_NOT_IGNORED', 'PRIVATE_REPORT_REPARSE_POINT', 'TOOL_PACKAGE_CHANGED', 'INVALID_PROBE_SNAPSHOT',
        'INVALID_PROBE_TARGET', 'INVALID_TRUSTED_PREFIX', 'INVALID_SOURCE_IP', 'INVALID_SOURCE_OBSERVATION', 'INVALID_SUPPLEMENT',
        'DUPLICATE_SUPPLEMENT_TARGET', 'SUPPLEMENT_TARGET_NOT_IN_SCOPE', 'SERVICE_RESPONSE_SCOPE_MISMATCH',
        'NETWORK_RESPONSE_SCOPE_MISMATCH', 'INVENTORY_SCOPE_MISMATCH', 'INPUT_SIZE_OR_TYPE_NOT_ALLOWED', 'INVALID_INPUT_JSON', 'INVALID_NAMED_VALUE_METADATA')
    $category = if ($_.Exception.Message -in $safeCodes) { $_.Exception.Message } else { 'PROBE_FAILED' }
    if ($null -ne $runDirectory -and (Test-Path -LiteralPath $runDirectory -PathType Container)) {
        try { Write-Record 'failed' "Aborted during ${stage}: $category. No disposition is available." @() }
        catch { [Console]::Error.WriteLine('{"status":"Failed","errorCategory":"AUDIT_RECORD_WRITE_FAILED"}') }
    }
    [Console]::Error.WriteLine((@{ status = 'Failed'; errorCategory = $category; stage = $stage; exceptionType = $_.Exception.GetType().FullName } | ConvertTo-Json -Compress))
    exit 1
}
