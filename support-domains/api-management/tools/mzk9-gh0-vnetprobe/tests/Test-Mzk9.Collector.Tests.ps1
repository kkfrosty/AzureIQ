#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'Mzk9.Collector.psm1') -Force
$modules = @(Get-Module -All 'ApimVnet.Collector')
if ($modules.Count -ne 1) { throw 'Expected exactly one shared reader module for isolated mocks.' }
$module = $modules[0]
Import-Module -ModuleInfo $module -Global
$workspace = [System.IO.Path]::GetFullPath((Join-Path $root '..\..\..\..'))
$temporary = Join-Path $workspace ('.azureiq\tmp\mzk9-reader-' + [guid]::NewGuid().ToString('N'))
$configDirectory = Join-Path $temporary 'config'
$profilePath = Join-Path $configDirectory 'azureiq.yaml'
$configPath = Join-Path $configDirectory 'local.azureiq.json'
$subscription = '00000000-0000-0000-0000-000000000001'
$configuration = @{ schemaVersion = 1; scope = @{ tenantId = '00000000-0000-0000-0000-000000000002'; subscriptionIds = @($subscription) }; identity = @{ apimVnetReaderPrincipal = 'example-reader' } }
$account = @{ tenantId = $configuration.scope.tenantId; id = $subscription; environmentName = 'AzureCloud'; state = 'Enabled'; user = @{ name = 'example-reader' } }
$collectionId = "/subscriptions/$subscription/providers/Microsoft.ApiManagement/service"
$collectionUri = Get-ApimReadUri $collectionId $subscription
$serviceId = "/subscriptions/$subscription/resourceGroups/example/providers/Microsoft.ApiManagement/service/example"
$serviceUri = Get-ApimReadUri $serviceId $subscription
$secondId = "$serviceId-second"
$state = @{ Account = $account; Responses = @{}; Queries = [System.Collections.Generic.List[object]]::new(); AccountChecks = 0; MismatchAt = 0; FailureKey = $null; Previous = '' }
$script:checks = 0
function Check {
    param([bool]$Value, [string]$Message)
    if (-not $Value) { throw "FAILED: $Message" }
    $script:checks++
}
function Reset-State {
    $state.Responses.Clear(); $state.Queries.Clear(); $state.AccountChecks = 0; $state.MismatchAt = 0; $state.FailureKey = $null; $state.Previous = ''
}
function Throws {
    param([scriptblock]$Action, [string]$Category)
    $caught = $null
    try { & $Action | Out-Null } catch { $caught = $_.Exception.Message }
    Check ($caught -eq $Category) "Expected safe abort $Category"
}
try {
    $null = New-Item -ItemType Directory -Path $configDirectory -Force
    "schemaVersion: 1`nsafety:`n  requireExactScope: true`n" | Set-Content -LiteralPath $profilePath -Encoding utf8NoBOM
    $configuration | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath -Encoding utf8NoBOM
    & $module {
        param($State)
        $script:mzk9State = $State
        function script:Get-Command {
            [CmdletBinding()]
            param([string]$Name)
            return @{ Name = $Name }
        }
        function script:Invoke-ReaderCli {
            param([string[]]$Arguments)
            if ($Arguments[0] -eq 'account' -and $Arguments[1] -eq 'show') {
                $script:mzk9State.AccountChecks++
                $script:mzk9State.Previous = 'account'
                $account = $script:mzk9State.Account.Clone()
                if ($script:mzk9State.AccountChecks -eq $script:mzk9State.MismatchAt) { $account.id = '00000000-0000-0000-0000-000000000003' }
                return $account
            }
            if ($Arguments[0] -ne 'rest' -or $Arguments[2] -ne 'get' -or
                $Arguments[6] -ne $script:mzk9State.Account.id -or $script:mzk9State.Previous -ne 'account') { throw 'UNEXPECTED_COMMAND' }
            $script:mzk9State.Previous = 'rest'
            $key = $Arguments[4]
            if ($Arguments.Count -gt 7 -and $Arguments[7] -eq '--url-parameters') {
                $queryAt = [array]::IndexOf($Arguments, '--query')
                $last = if ($queryAt -ge 0) { $queryAt - 1 } else { $Arguments.Count - 1 }
                $key += '|' + ($Arguments[8..$last] -join ',')
            }
            $script:mzk9State.Queries.Add(@{ key = $key; arguments = $Arguments })
            if ($key -eq $script:mzk9State.FailureKey) { throw 'ACCESS_DENIED' }
            if (-not $script:mzk9State.Responses.ContainsKey($key)) { throw 'UNEXPECTED_URI' }
            return $script:mzk9State.Responses[$key]
        }
    } $state
    $profile = Get-ApimReaderProfile -WorkspaceRoot $temporary
    $state.Responses[$collectionUri] = @{ value = @(@{ id = $serviceId }); nextLink = "$collectionUri&`$skiptoken=safe%2Btoken%3D" }
    $state.Responses[$collectionUri + '|$skiptoken=safe+token='] = @{ value = @(@{ id = $secondId }) }
    $inventory = Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service'
    Check ($inventory.complete -and $inventory.items.Count -eq 2 -and $state.Queries.Count -eq 2) 'Subscription discovery follows all pages in the exact authorized collection'
    Check ($state.Queries[1].arguments[8] -eq '$skiptoken=safe+token=' -and $state.AccountChecks -eq 3) 'Encoded continuation is decoded into argument arrays with context checked before every GET'
    Reset-State
    $state.Responses[$collectionUri] = @{ value = @(@{ id = $serviceId }); nextLink = 'https://attacker.example.invalid/resource' }
    $inventory = Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service'
    Check (-not $inventory.complete -and $inventory.errorCategory -eq 'PAGING_LINK_NOT_ALLOWED' -and $state.Queries.Count -eq 1) 'Untrusted paging origin is never queried and incomplete discovery is explicit'
    Reset-State
    $state.Responses[$collectionUri] = @{ value = @(@{ id = $serviceId }); nextLink = "$collectionUri&`$skiptoken=second" }
    $state.FailureKey = $collectionUri + '|$skiptoken=second'
    $inventory = Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service'
    Check (-not $inventory.complete -and $inventory.errorCategory -eq 'ACCESS_DENIED' -and $inventory.items.Count -eq 1) 'Denied later page preserves partial candidates without a complete or negative result'
    Reset-State
    $state.Responses[$collectionUri] = @{ value = @(@{ id = $serviceId }); nextLink = "$collectionUri&`$skiptoken=second" }
    $state.Responses[$collectionUri + '|$skiptoken=second'] = @{ value = @(@{ id = $serviceId }) }
    $inventory = Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service'
    Check (-not $inventory.complete -and $inventory.errorCategory -eq 'DUPLICATE_INVENTORY_ITEM') 'Duplicate paged resources are an explicit completeness gap, not duplicate verified targets'
    Reset-State
    $state.Responses[$collectionUri] = @{ value = @(0..1000 | ForEach-Object { @{ id = "$serviceId-$_" } }) }
    $inventory = Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service'
    Check (-not $inventory.complete -and $inventory.items.Count -eq 1000 -and $inventory.errorCategory -eq 'INVENTORY_LIMIT_EXCEEDED') 'The 1000-item limit is measured and cannot silently report completeness'
    Reset-State
    Throws { Get-Mzk9Snapshot -WorkspaceRoot $temporary -ResourceId $serviceId.Replace('000000000001', '000000000003') } 'CROSS_SUBSCRIPTION_READ_DENIED'
    Check ($state.Queries.Count -eq 0) 'Out-of-scope explicit IDs issue zero resource queries'
    Reset-State
    $state.Responses[$serviceUri] = @{ id = $serviceId; location = 'eastus'; sku = @{ name = 'Basic'; capacity = 1 }
        properties = @{ virtualNetworkType = 'None'; additionalLocations = @() } }
    $state.Responses[(Get-ApimReadUri "$serviceId/networkstatus" $subscription)] = @()
    $snapshot = Get-Mzk9Snapshot -WorkspaceRoot $temporary -ResourceId $serviceId
    Check ($snapshot.services.Count -eq 1 -and $snapshot.collectionScope -eq 'ExplicitTargets' -and $snapshot.network.Count -eq 0) 'Exact-target collection reuses the reader without unrelated network inventory for a noninjected Basic service'
    Check ($null -ne $snapshot.services[0].closingService -and $state.Queries.Count -eq 3) 'APIM configuration is re-read for explicit drift evidence'
    Check (-not $snapshot.services[0].ContainsKey('namedValues')) 'Named Values are not read by default'
    $valuesUri = Get-ApimReadUri "$serviceId/namedValues" $subscription
    $state.Responses[$valuesUri] = @{
        value = @(@{ id = "$serviceId/namedValues/plain"; name = 'plain-example'; isSecret = $false; isKeyVault = $false; plaintext = 'PRIVATE-SENTINEL' })
        nextLink = "$valuesUri&`$top=1&`$skip=1"
    }
    $state.Responses[$valuesUri + '|$top=1,$skip=1'] = @{
        value = @(@{ id = "$serviceId/namedValues/vault"; name = 'vault-example'; isSecret = $true; isKeyVault = $true
            lastAccessUtc = '2026-11-25T10:00:00Z'; syncStatus = 'Success'; secretIdentifier = 'PRIVATE-SENTINEL' })
    }
    $snapshot = Get-Mzk9Snapshot -WorkspaceRoot $temporary -ResourceId $serviceId -IncludeNamedValues
    $metadata = $snapshot.services[0].namedValues
    Check ($metadata.complete -and $metadata.items.Count -eq 2 -and $metadata.items[0].type -eq 'Plain' -and
        $metadata.items[1].type -eq 'Key Vault') 'Scoped opt-in pages Named Values and classifies plain and Key Vault metadata'
    $projectedCalls = @($state.Queries | Where-Object key -like "$valuesUri*")
    Check ($projectedCalls.Count -eq 2 -and @($projectedCalls | Where-Object {
        '--query' -in $_.arguments -and $_.arguments[-1] -notmatch 'properties\.value|secretIdentifier|identityClientId|[!%"]'
    }).Count -eq 2 -and ($metadata | ConvertTo-Json -Depth 10) -notmatch 'PRIVATE-SENTINEL') 'Every page uses a Windows-safe CLI projection; item values and vault references are discarded'
    $state.FailureKey = $valuesUri
    $snapshot = Get-Mzk9Snapshot -WorkspaceRoot $temporary -ResourceId $serviceId -IncludeNamedValues
    Check (-not $snapshot.services[0].namedValues.complete -and $snapshot.services[0].namedValues.errorCategory -eq 'ACCESS_DENIED') 'Denied Named Values inventory is reported as incomplete, not empty'
    Reset-State
    $networkBase = "/subscriptions/$subscription/resourceGroups/example/providers/Microsoft.Network"
    $vnetId = "$networkBase/virtualNetworks/example"
    $subnetId = "$vnetId/subnets/apim"
    $gatewaySubnetId = "$vnetId/subnets/gateway"
    $nsgId = "$networkBase/networkSecurityGroups/example"
    $gatewayId = "$networkBase/applicationGateways/example"
    $state.Responses[$serviceUri] = @{ id = $serviceId; location = 'eastus'; sku = @{ name = 'Premium'; capacity = 1 }
        properties = @{ virtualNetworkType = 'Internal'; virtualNetworkConfiguration = @{ subnetResourceId = $subnetId }; additionalLocations = @(); provisioningState = 'Succeeded' } }
    $state.Responses[(Get-ApimReadUri "$serviceId/networkstatus" $subscription)] = @()
    $state.Responses[(Get-ApimReadUri $subnetId $subscription)] = @{ id = $subnetId; properties = @{ addressPrefix = '10.0.0.0/24'; networkSecurityGroup = @{ id = $nsgId } } }
    $state.Responses[(Get-ApimReadUri $vnetId $subscription)] = @{ id = $vnetId; location = 'eastus'; properties = @{} }
    $state.Responses[(Get-ApimReadUri $nsgId $subscription)] = @{ id = $nsgId; properties = @{ securityRules = @(); defaultSecurityRules = @() } }
    $gateway = @{ id = $gatewayId; properties = @{ gatewayIPConfigurations = @(@{ properties = @{ subnet = @{ id = $gatewaySubnetId } } }) } }
    foreach ($type in @('applicationGateways', 'networkInterfaces', 'publicIPAddresses', 'loadBalancers')) {
        $uri = Get-ApimReadUri "/subscriptions/$subscription/providers/Microsoft.Network/$type" $subscription
        $state.Responses[$uri] = @{ value = @() }
        if ($type -eq 'applicationGateways') { $state.Responses[$uri].value = @($gateway) }
    }
    $state.Responses[(Get-ApimReadUri $gatewayId $subscription)] = $gateway
    $state.Responses[(Get-ApimReadUri $gatewaySubnetId $subscription)] = @{ id = $gatewaySubnetId; properties = @{ addressPrefix = '10.1.0.0/24' } }
    $snapshot = Get-Mzk9Snapshot -WorkspaceRoot $temporary -ResourceId $serviceId
    Check ($snapshot.network.applicationGateways.complete -and $snapshot.gatewayRechecks.Count -eq 1) 'Injected Classic collection inventories and rechecks Application Gateway configuration'
    Check ($snapshot.network.gatewaySubnets.Count -eq 1 -and $snapshot.network.gatewaySubnets[0].resource.id -eq $gatewaySubnetId) 'Gateway subnet references are collected only through the same guarded reader'
    Check (@($snapshot.services[0].snapshot.regions[0].readEvidence | Where-Object resourceKind -eq 'networkSecurityGroup').Count -eq 1) 'The full probe retains region-specific NSG provenance'
    Check ($state.AccountChecks -eq $state.Queries.Count + 1) 'Every injected-service and proxy/subnet GET has an immediately preceding unchanged-context check'
    Reset-State
    $state.FailureKey = $serviceUri
    $snapshot = Get-Mzk9Snapshot -WorkspaceRoot $temporary -ResourceId $serviceId
    Check ($snapshot.services[0].readError -eq 'ACCESS_DENIED' -and $null -eq $snapshot.services[0].snapshot) 'Missing APIM permissions become an explicit per-target evidence gap'
    Reset-State
    $state.Responses[$collectionUri] = @{ value = @(@{ id = $serviceId }); nextLink = "$collectionUri&`$skiptoken=second" }
    $state.MismatchAt = 2
    Throws { Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service' } 'SCOPE_MISMATCH'
    Check ($state.Queries.Count -eq 1) 'Mid-run account drift aborts before the next resource query'
} finally {
    Import-Module (Join-Path $root '..\vnet-check\ApimVnet.Collector.psm1') -Force
    Remove-Item -LiteralPath $profilePath, $configPath
    Remove-Item -LiteralPath $configDirectory
    Remove-Item -LiteralPath $temporary
}
[pscustomobject]@{ Status = 'PASS'; Assertions = $script:checks; AzureCalls = 0; Collector = 'mocked' }
