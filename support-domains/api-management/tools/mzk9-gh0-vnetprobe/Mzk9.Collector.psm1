#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\vnet-check\ApimVnet.Collector.psm1') -Force

function Get-Mzk9Snapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkspaceRoot, [string[]]$ResourceId = @(), [switch]$IncludeNamedValues)
    $profile = Get-ApimReaderProfile -WorkspaceRoot $WorkspaceRoot
    $subscription = [string]$profile.configuration.scope.subscriptionIds[0]
    foreach ($id in $ResourceId) {
        if ($id -notmatch '^/subscriptions/[0-9a-f-]{36}/resourceGroups/[A-Za-z0-9_.()-]{1,90}/providers/Microsoft\.ApiManagement/service/[A-Za-z0-9-]{1,50}$') {
            throw 'RESOURCE_PATH_NOT_ALLOWED'
        }
        $null = Get-ApimReadUri $id $subscription
    }
    $startedAt = [datetimeoffset]::UtcNow.ToString('o')
    $inventory = if ($ResourceId.Count -eq 0) {
        Get-ApimScopedInventory -Profile $profile -ResourceType 'Microsoft.ApiManagement/service'
    } else {
        @{ items = @($ResourceId | Select-Object -Unique | ForEach-Object { @{ id = $_ } })
            complete = $true; errorCategory = $null; source = 'Explicit authorized ARM IDs'; apiVersion = '2024-05-01'; reads = @() }
    }
    $services = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in @($inventory.items | Select-Object -First 100)) {
        $id = [string]$candidate.id
        if ($id -notmatch '/resourceGroups/([^/]+)/providers/Microsoft\.ApiManagement/service/([^/]+)$') { throw 'INVALID_INVENTORY_RESPONSE' }
        $group = $Matches[1]
        $name = $Matches[2]
        $entry = @{ resourceId = $id; snapshot = $null; readError = $null; closingService = $null; closingEvidence = @(); closingError = $null }
        try {
            $entry.snapshot = Get-ApimVnetSnapshot -WorkspaceRoot $WorkspaceRoot -ServiceName $name -ResourceGroup $group -ReaderProfile $profile
            if ([string]$entry.snapshot.service.id -ne $id) { throw 'SERVICE_RESPONSE_SCOPE_MISMATCH' }
            $closingReads = [System.Collections.Generic.List[object]]::new()
            try {
                $entry.closingService = Invoke-ApimConfigurationRead -Profile $profile -ResourceId $id -Kind 'apim-service-recheck' -Reads $closingReads
                if ([string]$entry.closingService.id -ne $id) { throw 'SERVICE_RESPONSE_SCOPE_MISMATCH' }
            } catch {
                if (-not (Test-OptionalReadFailure $_.Exception.Message)) { throw }
                $entry.closingError = $_.Exception.Message
            }
            $entry.closingEvidence = $closingReads.ToArray()
        } catch {
            if (-not (Test-OptionalReadFailure $_.Exception.Message)) { throw }
            $entry.readError = $_.Exception.Message
        }
        if ($IncludeNamedValues -and $null -ne $entry.snapshot) {
            $entry.namedValues = Get-ApimScopedInventory -Profile $profile -NamedValuesFor $id
        }
        $services.Add($entry)
    }
    $network = @{}
    if (@($services | Where-Object { $null -ne $_.snapshot -and $_.snapshot.service.sku.name -in @('Developer', 'Premium') -and
        $_.snapshot.service.properties.virtualNetworkType -in @('Internal', 'External') }).Count -gt 0) {
        foreach ($type in @('applicationGateways', 'networkInterfaces', 'publicIPAddresses', 'loadBalancers')) {
            $network[$type] = Get-ApimScopedInventory -Profile $profile -ResourceType "Microsoft.Network/$type"
        }
    }
    $gatewayRechecks = [System.Collections.Generic.List[object]]::new()
    if ($network.ContainsKey('applicationGateways')) {
        foreach ($gateway in @($network.applicationGateways.items | Select-Object -First 100)) {
            $reads = [System.Collections.Generic.List[object]]::new()
            $entry = @{ resourceId = $gateway.id; resource = $null; errorCategory = $null; reads = @() }
            try {
                $entry.resource = Invoke-ApimConfigurationRead -Profile $profile -ResourceId $gateway.id -Kind 'application-gateway-recheck' -Reads $reads
                if ([string]$entry.resource.id -ne [string]$gateway.id) { throw 'NETWORK_RESPONSE_SCOPE_MISMATCH' }
            }
            catch {
                if (-not (Test-OptionalReadFailure $_.Exception.Message)) { throw }
                $entry.errorCategory = $_.Exception.Message
            }
            $entry.reads = $reads.ToArray()
            $gatewayRechecks.Add($entry)
        }
        $subnets = [System.Collections.Generic.List[object]]::new()
        foreach ($gateway in @($network.applicationGateways.items | Select-Object -First 100)) {
            foreach ($configuration in @($gateway.properties['gatewayIPConfigurations'] | Where-Object { $null -ne $_ })) {
                $subnetId = [string]$configuration.properties['subnet']['id']
                if ([string]::IsNullOrWhiteSpace($subnetId)) { continue }
                $reads = [System.Collections.Generic.List[object]]::new()
                $entry = @{ gatewayId = $gateway.id; resource = $null; errorCategory = $null; reads = @() }
                try {
                    $entry.resource = Invoke-ApimConfigurationRead -Profile $profile -ResourceId $subnetId -Kind 'gateway-subnet' -Reads $reads
                    if ([string]$entry.resource.id -ne $subnetId) { throw 'NETWORK_RESPONSE_SCOPE_MISMATCH' }
                } catch {
                    if (-not (Test-OptionalReadFailure $_.Exception.Message) -and
                        $_.Exception.Message -notin @('CROSS_SUBSCRIPTION_READ_DENIED', 'RESOURCE_PATH_NOT_ALLOWED')) { throw }
                    $entry.errorCategory = $_.Exception.Message
                }
                $entry.reads = $reads.ToArray()
                $subnets.Add($entry)
            }
        }
        $network.gatewaySubnets = $subnets.ToArray()
    }
    return @{
        schemaVersion = 1; capturedAt = [datetimeoffset]::UtcNow.ToString('o'); collectionStartedAt = $startedAt
        inventory = $inventory; services = $services.ToArray(); network = $network
        gatewayRechecks = $gatewayRechecks.ToArray()
        assessedAllCandidates = ($inventory.items.Count -le 100)
        collectionScope = $(if ($ResourceId.Count -eq 0) { 'AuthorizedSubscription' } else { 'ExplicitTargets' })
        source = 'Azure CLI / allowlisted ARM GETs, API 2024-05-01'
        consistency = 'Sequential reads, not atomic. APIM and up to 100 Application Gateway configurations are rechecked; subnet/NSG changes between reads and changes outside the observation interval remain unverified.'
    }
}

Export-ModuleMember -Function Get-Mzk9Snapshot
