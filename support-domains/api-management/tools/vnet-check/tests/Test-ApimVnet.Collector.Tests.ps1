#Requires -Version 7.4
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $toolRoot 'ApimVnet.Collector.psm1') -Force
Import-Module (Join-Path $toolRoot 'ApimVnet.Rules.psm1') -Force
$module = Get-Module 'ApimVnet.Collector'
$workspaceRoot = [System.IO.Path]::GetFullPath((Join-Path $toolRoot '..\..\..\..'))
$fixtureRoot = Join-Path $workspaceRoot ('.azureiq\tmp\apim-collector-tests-' + [guid]::NewGuid().ToString('N'))
$configDirectory = Join-Path $fixtureRoot 'config'
$null = New-Item -ItemType Directory -Path $configDirectory -Force
$profilePath = Join-Path $configDirectory 'azureiq.yaml'
$configPath = Join-Path $configDirectory 'local.azureiq.json'
$fakeCliPath = Join-Path $fixtureRoot $(if ($IsWindows) { 'fake az.cmd' } else { 'fake az' })
$script:assertions = 0
function Check {
    param([bool]$Value, [string]$Description)
    if (-not $Value) { throw "FAILED: $Description" }
    $script:assertions++
}

$subscription = '00000000-0000-0000-0000-000000000001'
$configuration = @{
    schemaVersion = 1
    scope = @{ tenantId = '00000000-0000-0000-0000-000000000002'; subscriptionIds = @($subscription) }
    identity = @{ apimVnetReaderPrincipal = 'example-reader' }
}
$account = @{ tenantId = $configuration.scope.tenantId; id = $subscription; environmentName = 'AzureCloud'; state = 'Enabled'; user = @{ name = 'example-reader' } }
$baseId = "/subscriptions/$subscription/resourceGroups/example/providers"
$serviceId = "$baseId/Microsoft.ApiManagement/service/example"
$vnetId = "$baseId/Microsoft.Network/virtualNetworks/example"
$subnetId = "$vnetId/subnets/apim"
$nsgId = "$baseId/Microsoft.Network/networkSecurityGroups/example"
$routesId = "$baseId/Microsoft.Network/routeTables/example"
$responses = @{
    (Get-ApimReadUri $serviceId $subscription) = @{
        id = $serviceId; etag = 'private-version-label'; location = 'eastus'; sku = @{ name = 'Premium'; capacity = 1 }
        properties = @{ virtualNetworkType = 'Internal'; virtualNetworkConfiguration = @{ subnetResourceId = $subnetId }; additionalLocations = @() }
    }
    (Get-ApimReadUri $subnetId $subscription) = @{
        id = $subnetId; properties = @{
            addressPrefix = '10.0.0.0/24'; delegations = @()
            networkSecurityGroup = @{ id = $nsgId }; routeTable = @{ id = $routesId }
        }
    }
    (Get-ApimReadUri $vnetId $subscription) = @{ id = $vnetId; location = 'eastus'; properties = @{ dhcpOptions = @{ dnsServers = @() } } }
    (Get-ApimReadUri $nsgId $subscription) = @{ id = $nsgId; properties = @{ securityRules = @(); defaultSecurityRules = @() } }
    (Get-ApimReadUri $routesId $subscription) = @{ id = $routesId; properties = @{ routes = @() } }
    (Get-ApimReadUri "$serviceId/networkstatus" $subscription) = @(
        @{ location = 'eastus'; networkStatus = @{ connectivityStatus = @() } },
        @{ location = 'westus'; networkStatus = @{ connectivityStatus = @() } }
    )
}
$state = @{
    Account = $account; Responses = $responses; AccountChecks = 0; ResourceReads = 0
    PreviousCommand = ''; MismatchAt = 0; FailedUri = $null; Failure = $null; Writes = 0
}

try {
    "schemaVersion: 1`nsafety:`n  requireExactScope: true`n" | Set-Content -LiteralPath $profilePath -Encoding utf8NoBOM
    $configuration | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath -Encoding utf8NoBOM
    & $module {
        param($State)
        $script:mockState = $State
        function script:Get-Command {
            [CmdletBinding()]
            param([string]$Name)
            return @{ Name = $Name }
        }
        function script:Invoke-ReaderCli {
            param([string[]]$Arguments)
            if ($Arguments[0] -eq 'account' -and $Arguments[1] -eq 'show') {
                $script:mockState.AccountChecks++
                $script:mockState.PreviousCommand = 'account'
                $account = $script:mockState.Account.Clone()
                if ($script:mockState.MismatchAt -eq $script:mockState.AccountChecks) {
                    $account.id = '00000000-0000-0000-0000-000000000003'
                }
                return $account
            }
            if ($Arguments[0] -ne 'rest' -or $Arguments[2] -ne 'get' -or
                $Arguments[6] -ne $script:mockState.Account.id) {
                $script:mockState.Writes++
                throw 'UNEXPECTED_COMMAND'
            }
            if ($script:mockState.PreviousCommand -ne 'account') { throw 'MISSING_SCOPE_RECHECK' }
            $script:mockState.PreviousCommand = 'rest'
            $script:mockState.ResourceReads++
            $uri = $Arguments[4]
            if ($uri -eq $script:mockState.FailedUri) { throw $script:mockState.Failure }
            if (-not $script:mockState.Responses.ContainsKey($uri)) { throw 'UNEXPECTED_URI' }
            return $script:mockState.Responses[$uri]
        }
    } $state
    $preflight = Test-ApimVnetReader -WorkspaceRoot $fixtureRoot
    Check ($preflight.status -eq 'Ready' -and $state.ResourceReads -eq 0 -and $state.AccountChecks -eq 1) 'Authentication preflight validates scope without Azure resource reads'
    $state.AccountChecks = 0
    $snapshot = Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example
    Check ($state.ResourceReads -eq 6 -and $state.AccountChecks -eq 7) 'Every resource read is preceded by an exact context check'
    Check ($state.Writes -eq 0) 'Only account show and ARM GET commands are issued'
    Check ($snapshot.regions.Count -eq 1 -and $null -ne $snapshot.regions[0].routeTable) 'Subnet references are followed for route evidence'
    $regionalNsgReads = @($snapshot.regions[0].readEvidence | Where-Object resourceKind -eq 'networkSecurityGroup')
    Check ($snapshot.regions[0].readEvidence.Count -eq 4 -and $regionalNsgReads.Count -eq 1 -and
        $regionalNsgReads[0].completedAt -le $snapshot.capturedAt) 'Regional evidence identifies the exact NSG read interval, excluding service/native reads'
    Check ($snapshot.nativeNetworkStatus.locations.Count -eq 2) 'Native status bare-array response is preserved'
    $collection = $snapshot.collectionEvidence
    Check ($collection.transport -eq 'azure-cli-arm-get' -and $collection.reads.Count -eq 6) 'Collection declares its transport and every attempted resource read'
    Check (@($collection.reads | Where-Object { $_.startedAt -gt $_.completedAt -or $_.apiVersion -ne '2024-05-01' }).Count -eq 0) 'Each read preserves a bounded observation interval and API version'
    Check ($collection.reads[0].etagDigest -match '^[a-f0-9]{64}$' -and $collection.consistency -match 'not an atomic snapshot') 'Returned ETags are fingerprinted without claiming cross-resource consistency'
    Check (($collection | ConvertTo-Json -Depth 10) -notmatch 'private-version-label|00000000-|example-reader|/subscriptions/') 'Sanitized collection evidence does not leak ETags, identity or resource paths'
    $assessment = Invoke-ApimVnetAssessment $snapshot
    $overview = Get-ApimVnetTargetOverview -Snapshot $snapshot -Report $assessment -IncludePrivateDetails
    Check ($overview.serviceName -eq 'example' -and $overview.resourceGroup -eq 'example' -and $overview.skuName -eq 'Premium' -and $overview.capacity -eq 1) 'Collector responses identify the real target and SKU in the private projection'
    Check ($overview.regions[0].vnetName -eq 'example' -and $overview.regions[0].subnetName -eq 'apim' -and $overview.regions[0].subnetPrefixes[0] -eq '10.0.0.0/24') 'Referenced VNet/subnet metadata is available for the operator overview'
    $service = $responses[(Get-ApimReadUri $serviceId $subscription)]
    $service.properties.additionalLocations = $null
    $singleRegion = Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example
    Check ($singleRegion.regions.Count -eq 1) 'Null additionalLocations preserves the single primary region'
    $service.properties.additionalLocations = @(@{ location = 'eastus'; sku = @{ name = 'Premium'; capacity = 2 }; virtualNetworkConfiguration = @{ subnetResourceId = $subnetId } })
    $multiRegion = Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example
    Check ($multiRegion.regions.Count -eq 2 -and $multiRegion.regions[1].capacity -eq 2) 'Additional-location capacity is read from ARM sku.capacity'
    $service.properties.additionalLocations = @()
    $state.FailedUri = Get-ApimReadUri "$serviceId/networkstatus" $subscription
    $state.Failure = 'UNSUPPORTED_OR_BAD_REQUEST'
    $snapshot = Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example
    Check (-not $snapshot.nativeNetworkStatus.available -and $snapshot.nativeNetworkStatus.errorCategory -eq $state.Failure) 'Unsupported native API is an explicit gap'
    $state.FailedUri = Get-ApimReadUri $nsgId $subscription
    $state.Failure = 'ACCESS_DENIED'
    $snapshot = Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example
    Check ($null -eq $snapshot.regions[0].networkSecurityGroup -and 'NETWORK_RULE_ACCESS_DENIED' -in $snapshot.regions[0].evidenceGaps) 'Denied NSG read preserves attached reference and gap category'
    Check (@($snapshot.collectionEvidence.reads | Where-Object { $_.resourceKind -eq 'networkSecurityGroup' -and $_.status -eq 'ACCESS_DENIED' }).Count -eq 1) 'Optional read failure retains a safe operation result in collection diagnostics'
    $service = $responses[(Get-ApimReadUri $serviceId $subscription)]
    $service.sku.name = 'PremiumV2'
    $responses[(Get-ApimReadUri $subnetId $subscription)].properties.delegations = @(@{ properties = @{ serviceName = 'Microsoft.Web/hostingEnvironments' } })
    $state.FailedUri = $null
    $snapshot = Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example
    $report = Invoke-ApimVnetAssessment $snapshot
    Check ($report.skuFamily -eq 'premium-v2') 'Collected SKU selects Premium v2 rules without user selection'
    $state.AccountChecks = 0
    $state.ResourceReads = 0
    $state.MismatchAt = 3
    $errorCategory = $null
    try { Get-ApimVnetSnapshot -WorkspaceRoot $fixtureRoot -ServiceName example -ResourceGroup example | Out-Null }
    catch { $errorCategory = $_.Exception.Message }
    Check ($errorCategory -eq 'SCOPE_MISMATCH' -and $state.ResourceReads -eq 1) 'Mid-run scope drift stops before the next resource read'
    if ($IsWindows -or $IsLinux) {
        Import-Module (Join-Path $toolRoot 'ApimVnet.Collector.psm1') -Force
        $module = Get-Module 'ApimVnet.Collector'
        & $module {
            param($Path)
            $script:fakeCliPath = $Path
            function script:Get-Command {
                [CmdletBinding()]
                param([string]$Name, [string]$CommandType)
                return @(@{ Source = $script:fakeCliPath }, @{ Source = 'non-executable-companion' })
            }
        } $fakeCliPath
        $successScript = if ($IsWindows) { "@echo off`necho {`"ok`":true}`n" } else { "#!/bin/sh`nprintf '%s\n' '{`"ok`":true}'`n" }
        $successScript | Set-Content -LiteralPath $fakeCliPath -Encoding ascii -NoNewline
        if ($IsLinux) {
            [System.IO.File]::SetUnixFileMode($fakeCliPath,
                [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        }
        $response = & $module { Invoke-ReaderCli @('account', 'show') }
        Check ($response.ok -eq $true) 'Native launcher selects the first CLI match and executes a spaced path without Azure access'
        $errorScript = if ($IsWindows) { "@echo off`necho AuthorizationFailed private-detail 1>&2`nexit /b 1`n" } else { "#!/bin/sh`nprintf '%s\n' 'AuthorizationFailed private-detail' >&2`nexit 1`n" }
        $errorScript | Set-Content -LiteralPath $fakeCliPath -Encoding ascii -NoNewline
        $errorCategory = $null
        try { & $module { Invoke-ReaderCli @('account', 'show') } | Out-Null } catch { $errorCategory = $_.Exception.Message }
        Check ($errorCategory -eq 'ACCESS_DENIED') 'Native stderr is categorized without exposing private detail'
        if ($IsWindows) {
            $errorCategory = $null
            try { & $module { Invoke-ReaderCli @('account', 'show', '%PATH%') } | Out-Null } catch { $errorCategory = $_.Exception.Message }
            Check ($errorCategory -eq 'CLI_ARGUMENT_NOT_ALLOWED') 'Windows shell expansion is rejected before process execution'
        }
    }
} finally {
    Import-Module (Join-Path $toolRoot 'ApimVnet.Collector.psm1') -Force
    Remove-Item -LiteralPath $profilePath, $configPath
    Remove-Item -LiteralPath $configDirectory
    if (Test-Path -LiteralPath $fakeCliPath) { Remove-Item -LiteralPath $fakeCliPath }
    Remove-Item -LiteralPath $fixtureRoot
}
[pscustomobject]@{ Status = 'PASS'; Assertions = $script:assertions; AzureCalls = 0; Collector = 'mocked' }
