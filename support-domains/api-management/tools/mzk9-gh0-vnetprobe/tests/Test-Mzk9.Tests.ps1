#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'Mzk9.Rules.psm1') -Force
$now = [datetimeoffset]::UtcNow
$subscription = '00000000-0000-0000-0000-000000000001'
$base = "/subscriptions/$subscription/resourceGroups/example/providers"
$serviceId = "$base/Microsoft.ApiManagement/service/example"
$subnetId = "$base/Microsoft.Network/virtualNetworks/example/subnets/apim"
$gatewayId = "$base/Microsoft.Network/applicationGateways/example"
$script:checks = 0

function Check {
    param([bool]$Value, [string]$Message)
    if (-not $Value) { throw "FAILED: $Message" }
    $script:checks++
}

function Copy-Fixture {
    param($Value)
    return $Value | ConvertTo-Json -Depth 60 | ConvertFrom-Json -AsHashtable -Depth 60
}

function Rule {
    param([int]$Priority, [string]$Access, [string]$Source, [string]$Port)
    return @{ properties = @{ direction = 'Inbound'; protocol = 'Tcp'; priority = $Priority; access = $Access
        sourceAddressPrefix = $Source; sourcePortRange = '*'; destinationAddressPrefix = '*'; destinationPortRange = $Port } }
}

function Fixture {
    param([string]$Sku = 'Premium', [string]$Mode = 'Internal')
    $service = @{
        id = $serviceId; location = 'eastus'; sku = @{ name = $Sku; capacity = 1 }
        properties = @{
            platformVersion = 'stv2'; provisioningState = 'Succeeded'; virtualNetworkType = $Mode; virtualNetworkConfiguration = @{ subnetResourceId = $subnetId }
            additionalLocations = @(); publicNetworkAccess = 'Enabled'
            publicIPAddresses = @('192.0.2.10'); privateIPAddresses = @('10.0.0.4')
            managementApiUrl = 'https://example.management.azure-api.net'; gatewayUrl = 'https://example.azure-api.net'
            developerPortalUrl = 'https://example.developer.azure-api.net'
            hostnameConfigurations = @(
                @{ type = 'Management'; hostName = 'management.example.invalid'; certificateSource = 'Custom' },
                @{ type = 'Proxy'; hostName = 'api.example.invalid' }
            )
            publisherEmail = 'PRIVATE-SENTINEL'; certificatePassword = 'PRIVATE-SENTINEL'
        }
    }
    $nsg = @{ id = "$base/Microsoft.Network/networkSecurityGroups/example"; properties = @{
        securityRules = @((Rule 100 Allow ApiManagement 3443), (Rule 110 Allow '10.1.0.0/24' 443), (Rule 200 Deny '*' 443), (Rule 210 Deny '*' 3443))
        defaultSecurityRules = @((Rule 65000 Allow VirtualNetwork '*'), (Rule 65500 Deny '*' '*'))
    } }
    $snapshot = @{
        capturedAt = $now.ToString('o'); service = $service
        regions = @(@{ location = 'eastus'; subnet = @{ id = $subnetId; properties = @{ addressPrefix = '10.0.0.0/24'; networkSecurityGroup = @{ id = $nsg.id } } }
            networkSecurityGroup = $nsg })
        collectionEvidence = @{ reads = @() }
    }
    return @{ schemaVersion = 1; capturedAt = $now.ToString('o'); assessedAllCandidates = $true
        inventory = @{ complete = $true; items = @(); reads = @(); errorCategory = $null }
        services = @(@{ resourceId = $serviceId; snapshot = $snapshot; closingService = Copy-Fixture $service })
        network = @{}; gatewayRechecks = @()
    }
}

function Supplement {
    return @{ schemaVersion = 1; services = @(@{ resourceId = $serviceId; trustedIpRanges = @('10.1.0.0/24'); sourceObservations = @() }) }
}

function Assess {
    param($Fixture, $Supplement = (Supplement))
    return Invoke-Mzk9Assessment -Snapshot $Fixture -Supplement $Supplement -Now $now
}

function Gateway {
    param([string[]]$Hosts = @('api.example.invalid'), [string]$Override = '', [int]$Port = 443)
    return @{ id = $gatewayId; properties = @{
        frontendIPConfigurations = @(@{ id = "$gatewayId/frontendIPConfigurations/public"; properties = @{ publicIPAddress = @{ id = "$base/Microsoft.Network/publicIPAddresses/example" } } })
        frontendPorts = @(@{ id = "$gatewayId/frontendPorts/https"; properties = @{ port = 443 } })
        httpListeners = @(@{ id = "$gatewayId/httpListeners/public"; properties = @{ protocol = 'Https'; hostNames = $Hosts
            frontendIPConfiguration = @{ id = "$gatewayId/frontendIPConfigurations/public" }; frontendPort = @{ id = "$gatewayId/frontendPorts/https" } } })
        requestRoutingRules = @(@{ id = "$gatewayId/requestRoutingRules/public"; properties = @{ ruleType = 'Basic'; httpListener = @{ id = "$gatewayId/httpListeners/public" }
            backendAddressPool = @{ id = "$gatewayId/backendAddressPools/apim" }; backendHttpSettings = @{ id = "$gatewayId/backendHttpSettingsCollection/apim" } } })
        backendAddressPools = @(@{ id = "$gatewayId/backendAddressPools/apim"; properties = @{ backendAddresses = @(@{ ipAddress = '10.0.0.4' }) } })
        backendHttpSettingsCollection = @(@{ id = "$gatewayId/backendHttpSettingsCollection/apim"; properties = @{ port = $Port; protocol = 'Https'; hostName = $Override; pickHostNameFromBackendAddress = $false } })
        urlPathMaps = @(); sslCertificates = @(@{ properties = @{ data = 'PRIVATE-SENTINEL'; password = 'PRIVATE-SENTINEL' } })
    } }
}

function With-Gateway {
    param($Fixture, $Gateway)
    $Fixture.network.applicationGateways = @{ items = @($Gateway); complete = $true; reads = @() }
    $Fixture.gatewayRechecks = @(@{ resourceId = $Gateway.id; resource = Copy-Fixture $Gateway })
    return $Fixture
}

$fixture = Fixture
$result = Assess $fixture
$service = $result.report.services[0]
Check ($service.skuClassification -eq 'Classic' -and $service.platformVersion -eq 'stv2') 'Classic SKU is not confused with stv1 platform version'
Check ($service.vnetCriterion.status -eq 'Met' -and $service.regions.Count -eq 1) 'Observed injection mode and complete regional references meet the captured VNet clause'
Check (@($service.regions[0].nsgBoundaries | Where-Object status -ne 'Met').Count -eq 0) 'Declared limited 443 sources and ApiManagement 3443 plus higher-priority deny boundaries are evaluated'
Check ($service.currentIsolationCriterion.status -eq 'Unknown' -and $service.historicalExposure.status -eq 'Unknown') 'Passing components never imply complete or historical isolation'
Check ($service.advisoryListing.status -eq 'Unverified' -and $service.sourceTrafficEvidence.status -eq 'Unknown') 'Missing advisory and log evidence are explicitly unknown'
Check ($service.regions[0].publicVipObservation.count -eq 1 -and $service.regions[0].publicVipObservation.disposition -match '^None') 'Public platform VIP observation is separate from isolation disposition'
Check ($result.privateDetails[0].endpoints.management.Count -eq 2 -and $service.endpoints.managementHostCount -eq 2) 'Default recorded management URL and Management custom hostname are both discovered'
$endpointRecords = $result.privateDetails[0].endpoints.records
Check (@($endpointRecords | Where-Object type -eq 'Management').Count -eq 2 -and
    @($endpointRecords | Where-Object { $_.type -eq 'Management' -and $_.origin -eq 'Custom hostname' -and $_.url -eq 'https://management.example.invalid' }).Count -eq 1 -and
    @($endpointRecords | Where-Object type -eq 'DeveloperPortal').Count -eq 1) 'Private endpoint rows preserve built-in and custom management plus portal URLs'
$privateRegion = $result.privateDetails[0].regions[0]
Check ($privateRegion.publicIps[0] -eq '192.0.2.10' -and $privateRegion.privateIps[0] -eq '10.0.0.4' -and
    $privateRegion.subnetId -eq $subnetId -and $privateRegion.nsgId -eq "$base/Microsoft.Network/networkSecurityGroups/example") 'Private region preserves distinct public/internal IP roles and subnet/NSG association'
$boundaryChecks = $service.regions[0].nsgBoundaries
Check (($boundaryChecks[0].ruleResults | Where-Object priority -eq 110).status -eq 'Met' -and
    ($boundaryChecks[1].ruleResults | Where-Object priority -eq 100).reason -eq 'AllowedSourceMatchesCriterion' -and
    ($boundaryChecks[1].ruleResults | Where-Object priority -eq 210).reason -eq 'DeniesAllRemainingTraffic') 'Each port records its permitted allow and terminal deny without applying its criteria to the other port'
Check (($result.report | ConvertTo-Json -Depth 50) -notmatch 'PRIVATE-SENTINEL|management\.example|10\.0\.0\.4|/subscriptions/') 'Sanitized report omits raw secrets, hostnames, address literals and resource IDs'
Check (($result.privateDetails | ConvertTo-Json -Depth 50) -notmatch 'PRIVATE-SENTINEL') 'Private projection excludes unrelated credentials'

foreach ($sku in @('Basic', 'Standard', 'Developer', 'Premium')) {
    $result = Assess (Fixture -Sku $sku -Mode None)
    Check ($result.report.services[0].vnetCriterion.status -eq 'NotMet' -and $result.report.services[0].historicalExposure.status -eq 'Unknown') "Noninjected $sku does not meet the clause, without asserting actual access"
}
foreach ($sku in @('Consumption', 'StandardV2', 'PremiumV2')) {
    $result = Assess (Fixture -Sku $sku -Mode None)
    Check ($result.report.services[0].currentIsolationCriterion.status -eq 'NotApplicable' -and $result.report.summary.nsgBoundaryNotMet -eq 0) "$sku exclusion follows the second notice and skips classic controls"
}
$fixture = Fixture -Mode External
$fixture.services[0].snapshot.regions[0].networkSecurityGroup.properties.securityRules[1].properties.sourceAddressPrefix = 'Internet'
$result = Assess $fixture
Check ($result.report.services[0].regions[0].nsgBoundaries[0].status -eq 'NotMet' -and $result.report.services[0].currentIsolationCriterion.status -eq 'Unknown') 'External broad 443 allowance is a subnet-policy finding, not a blanket exposure disposition'
Check (($result.report.services[0].regions[0].nsgBoundaries[0].ruleResults | Where-Object priority -eq 110).status -eq 'NotMet') 'The failing 443 rule is identified separately from the port verdict'
$fixture = Fixture
$fixture.services[0].snapshot.regions[0].networkSecurityGroup.properties.securityRules = @((Rule 100 Deny '*' '*'), (Rule 200 Allow Internet 443))
Check ((Assess $fixture).report.services[0].regions[0].nsgBoundaries[0].status -eq 'Met') 'Earlier universal deny makes a later broad allow irrelevant'
$fixture = Fixture
$fixture.services[0].snapshot.regions[0].networkSecurityGroup = $null
Check ((Assess $fixture).report.services[0].regions[0].nsgBoundaries[0].status -eq 'Unknown') 'Unreadable attached NSG cannot mean isolated'
$fixture = Fixture
$fixture.services[0].snapshot.regions[0].networkSecurityGroup.properties.Remove('defaultSecurityRules')
Check ((Assess $fixture).report.services[0].regions[0].nsgBoundaries[1].status -eq 'Unknown') 'Missing default-rule evidence cannot pass'
$fixture = Fixture
$fixture.services[0].snapshot.service.properties.Remove('provisioningState')
$fixture.services[0].closingService = Copy-Fixture $fixture.services[0].snapshot.service
Check ((Assess $fixture).report.services[0].vnetCriterion.reason -eq 'DeploymentStateUnverified') 'Missing successful deployment evidence does not establish deployed VNet qualification'
$fixture = Fixture
$fixture.services[0].snapshot.regions[0].readEvidence = @(@{ resourceKind = 'networkSecurityGroup'; status = 'Succeeded'; apiVersion = '2024-05-01'
    startedAt = $now.AddSeconds(-2).ToString('o'); completedAt = $now.AddSeconds(-1).ToString('o') })
$check = (Assess $fixture).report.services[0].regions[0].nsgBoundaries[0]
Check ($check.observedAt -eq $now.AddSeconds(-1).ToString('o') -and $check.timeBasis -eq 'Recorded NSG read completion UTC') 'Per-check NSG time uses its actual read evidence rather than the report capture time'
$fixture = Fixture
Check ((Assess $fixture $null).report.services[0].regions[0].nsgBoundaries[0].status -eq 'Unknown') 'Private prefixes are not automatically trusted'
$fixture = Fixture
$fixture.services[0].snapshot.service.properties.additionalLocations = @(@{ location = 'westus'; virtualNetworkConfiguration = @{ subnetResourceId = "$base/Microsoft.Network/virtualNetworks/west/subnets/apim" } })
$fixture.services[0].closingService = Copy-Fixture $fixture.services[0].snapshot.service
$result = Assess $fixture
Check ($result.report.services[0].regions.Count -eq 2 -and $result.report.services[0].regions[1].nsgBoundaries[0].status -eq 'Unknown') 'Every additional region retains its missing control evidence'
$fixture.services[0].snapshot.service.properties.additionalLocations[0].virtualNetworkConfiguration = $null
$fixture.services[0].closingService = Copy-Fixture $fixture.services[0].snapshot.service
Check ((Assess $fixture).report.services[0].vnetCriterion.status -eq 'Unknown') 'Incomplete regional references prevent a VNet-clause roll-up'
$fixture = Fixture
$fixture.services[0].snapshot.service.properties.Remove('additionalLocations')
$fixture.services[0].closingService = Copy-Fixture $fixture.services[0].snapshot.service
Check ((Assess $fixture).report.services[0].vnetCriterion.status -eq 'Unknown') 'Absent additionalLocations is not complete deployment coverage'

$fixture = With-Gateway (Fixture) (Gateway)
Check ((Assess $fixture).report.services[0].proxyPaths[0].status -eq 'Met') 'Exact gateway-only listener and complete direct binding passes only that binding'
$fixture = With-Gateway (Fixture) (Gateway -Override 'management.example.invalid')
Check ((Assess $fixture).report.services[0].proxyPaths[0].status -eq 'NotMet') 'Gateway listener with management backend host override is detected'
$fixture = With-Gateway (Fixture) (Gateway -Hosts @())
Check ((Assess $fixture).report.services[0].proxyPaths[0].status -eq 'NotMet') 'Public catch-all host passthrough to shared APIM IP can forward management hostname'
$fixture = With-Gateway (Fixture) (Gateway -Hosts @() -Override 'api.example.invalid')
Check ((Assess $fixture).report.services[0].proxyPaths[0].status -eq 'Unknown') 'Host rewriting does not prove gateway-only admission on a catch-all'
$fixture = With-Gateway (Fixture) (Gateway -Hosts @('*.example.invalid'))
Check ((Assess $fixture).report.services[0].proxyPaths[0].status -eq 'Unknown') 'Wildcard listeners never receive an unjustified gateway-only pass'
$fixture = With-Gateway (Fixture) (Gateway -Port 3443)
Check ((Assess $fixture).report.services[0].proxyPaths[0].status -eq 'NotMet') 'Backend 3443 is assessed independently of frontend 443'
$fixture = With-Gateway (Fixture) (Gateway)
$gateway = $fixture.network.applicationGateways.items[0]
$gateway.properties.backendHttpSettingsCollection += @{ id = "$gatewayId/backendHttpSettingsCollection/unused"; properties = @{ port = 443; protocol = 'Https'; hostName = 'management.example.invalid'; pickHostNameFromBackendAddress = $false } }
$fixture.gatewayRechecks[0].resource = Copy-Fixture $gateway
Check ((Assess $fixture).report.summary.proxyBindingNotMet -eq 0) 'Dormant management settings are not mistaken for a routed management path'
$gateway.properties.requestRoutingRules[0].properties.ruleType = 'PathBasedRouting'
$gateway.properties.requestRoutingRules[0].properties.urlPathMap = @{ id = "$gatewayId/urlPathMaps/all" }
$gateway.properties.urlPathMaps = @(@{ id = "$gatewayId/urlPathMaps/all"; properties = @{
    defaultBackendAddressPool = @{ id = "$gatewayId/backendAddressPools/apim" }; defaultBackendHttpSettings = @{ id = "$gatewayId/backendHttpSettingsCollection/apim" }
    pathRules = @(@{ id = "$gatewayId/urlPathMaps/all/pathRules/management"; properties = @{ backendAddressPool = @{ id = "$gatewayId/backendAddressPools/apim" }; backendHttpSettings = @{ id = "$gatewayId/backendHttpSettingsCollection/unused" } } })
} })
$fixture.gatewayRechecks[0].resource = Copy-Fixture $gateway
Check ((Assess $fixture).report.summary.proxyBindingNotMet -eq 1) 'Path-based rules are joined to their backend settings, not just the default path'
$fixture = With-Gateway (Fixture) (Gateway)
$fixture.gatewayRechecks[0].resource.properties.backendHttpSettingsCollection[0].properties.hostName = 'management.example.invalid'
Check ((Assess $fixture).report.services[0].proxyPaths[0].reason -eq 'ProxyConfigurationDriftDetected') 'Proxy drift invalidates an earlier binding pass'
$fixture = Fixture
$fixture.services[0].closingService.properties.virtualNetworkType = 'External'
$result = Assess $fixture
Check ($result.report.services[0].consistency.apimDriftDetected -and $result.report.services[0].vnetCriterion.status -eq 'Unknown') 'APIM drift is detected and positive captured conditions are not current claims'
Check ($null -eq $result.report.services[0].regions[0].nsgBoundaries[0].ruleResults -and
    $null -eq $result.report.services[0].regions[0].nsgBoundaries[0].terminalPriority) 'Drift withdraws individual rule results and terminal deny evidence'
$fixture = Fixture -Mode None
$fixture.capturedAt = $now.AddMinutes(-31).ToString('o')
Check ((Assess $fixture).report.services[0].currentIsolationCriterion.reason -eq 'SnapshotStaleOrTimeUnverified') 'The 30-minute freshness threshold prevents a stale current-configuration disposition'

$fixture = Fixture
$extra = Supplement
$extra.services[0].advisoryListing = @{ status = 'Listed'; trackingId = 'MZK9-GH0'; source = 'CustomerServiceHealthImpactedResources'; observedAt = $now.ToString('o') }
Check ((Assess $fixture $extra).report.services[0].advisoryListing.status -eq 'Listed') 'Operator-recorded advisory listing is independent of component passes'
$extra.services[0].advisoryListing.status = 'NotListed'
$extra.services[0].advisoryListing.completeScopedView = $false
Check ((Assess $fixture $extra).report.services[0].advisoryListing.status -eq 'Unverified') 'Incomplete impacted-resource view is not a negative listing'
$extra.services[0].advisoryListing.completeScopedView = 'true'
Check ((Assess $fixture $extra).report.services[0].advisoryListing.status -eq 'Unverified') 'A string cannot impersonate boolean completeness'
$extra.services[0].advisoryListing.completeScopedView = $true
Check ((Assess $fixture $extra).report.services[0].advisoryListing.status -eq 'NotListedInVerifiedScopedView') 'Complete operator-recorded scoped view preserves observation time and separate status'
$extra = Supplement
$extra.services[0].sourceObservations = @(@{ source = 'ApiManagementGatewayLogs'; observedAt = $now.ToString('o'); clientIp = '10.1.0.4' })
$fixture.network.applicationGateways = @{ items = @(Gateway); complete = $true }
$fixture.network.applicationGateways.items[0].properties.frontendIPConfigurations[0].properties.privateIPAddress = '10.1.0.4'
$fixture.network.networkInterfaces = @{ complete = $true; items = @(@{ id = "$base/Microsoft.Network/networkInterfaces/example"; properties = @{ ipConfigurations = @(@{ properties = @{ privateIPAddress = '10.1.0.4' } }) } }) }
$result = Assess $fixture $extra
Check ($result.report.services[0].sourceObservations[0].candidateCount -eq 2 -and $result.report.services[0].sourceTrafficEvidence.managementActivity -eq 'NotEstablished') 'Overlapping private-IP matches remain candidate associations, not ownership or management traffic'
$trafficGateway = $result.privateDetails[0].applicationGateways[0]
Check ($trafficGateway.listeners[0].frontendPort -eq 443 -and $trafficGateway.listeners[0].backendPorts[0] -eq 443 -and
    $trafficGateway.listeners[0].name -eq 'public' -and 'ConfiguredAddressOrPublicIpReferenceMatch' -in $trafficGateway.matchBasis) 'Traffic-correlated gateway candidates include the corresponding configured listener and ports'
$extra.services[0].sourceObservations[0].clientIp = '198.51.100.24'
$result = Assess $fixture $extra
Check ($result.report.services[0].sourceObservations[0].status -eq 'Unknown' -and
    $result.privateDetails[0].applicationGateways.Count -eq 0) 'Unmatched traffic does not promote an unrelated gateway or imply no proxy'
$fixture = Fixture
$fixture.inventory.errorCategory = 'PRIVATE-SENTINEL'
$fixture.inventory.reads = @(@{ resourceKind = 'PRIVATE-SENTINEL'; status = 'PRIVATE-SENTINEL'; privatePayload = 'PRIVATE-SENTINEL' })
Check (((Assess $fixture).report | ConvertTo-Json -Depth 50) -notmatch 'PRIVATE-SENTINEL') 'Untrusted raw error and read-record fields cannot leak through sanitized evidence'
$fixture.services[0].namedValues = @{ complete = $true; items = @(
    @{ name = 'customer-fixture-plain'; type = 'Plain'; value = 'PRIVATE-SENTINEL' },
    @{ name = 'customer-fixture-secret'; type = 'Secret'; lastAccessUtc = '2026-11-26T03:02:01Z' },
    @{ name = 'customer-fixture-vault'; type = 'Key Vault'; lastAccessUtc = '2026-11-26T03:02:01+01:00'; syncStatus = 'Success'; secretIdentifier = 'PRIVATE-SENTINEL' },
    @{ name = 'customer-fixture-vault-failed'; type = 'Key Vault'; syncStatus = 'Failed' }
) }
$evaluated = Assess $fixture
$names = $evaluated.privateDetails[0].namedValues.items
Check ($names.Count -eq 4 -and $null -eq $names[1].lastAccessUtc -and $names[2].lastAccessUtc -match '^2026-11-26T02:02:01' -and
    $names[2].syncStatus -eq 'Success' -and $names[3].syncStatus -eq 'Failed' -and $null -eq $names[3].lastAccessUtc) 'Named Values metadata distinguishes successful access, failed access and missing timestamps'
Check (($evaluated.report | ConvertTo-Json -Depth 50) -notmatch 'customer-fixture-' -and
    ($evaluated.privateDetails | ConvertTo-Json -Depth 50) -notmatch 'PRIVATE-SENTINEL') 'Named Value names stay private and values and vault references never enter either report'
$empty = @{ schemaVersion = 1; capturedAt = $now.ToString('o'); services = @(); inventory = @{ complete = $false; errorCategory = 'ACCESS_DENIED' }; network = @{} }
Check ((Assess $empty $null).report.discovery.errorCategory -eq 'ACCESS_DENIED') 'Denied empty discovery remains explicit and does not mean no APIMs'

$workspace = [System.IO.Path]::GetFullPath((Join-Path $root '..\..\..\..'))
$fixturePath = Join-Path $workspace ('.azureiq\tmp\mzk9-fixture-' + [guid]::NewGuid().ToString('N') + '.json')
$entrypoint = Join-Path $root 'MZK9-GH0-VnetProbe.ps1'
$runDirectory = $null
$privateDirectory = $null
try {
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $fixturePath) -Force
    (Fixture -Sku Basic -Mode None) | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $fixturePath -Encoding utf8NoBOM
    $description = & pwsh -NoProfile -File $entrypoint -Describe | ConvertFrom-Json
    Check ($LASTEXITCODE -eq 0 -and -not $description.generatesTraffic -and -not $description.readsPoliciesOrSecrets) 'Metadata discovery makes no Azure or data-plane calls'
    $output = & pwsh -NoProfile -File $entrypoint -SnapshotPath $fixturePath | ConvertFrom-Json
    Check ($LASTEXITCODE -eq 2 -and $output.AssessmentMode -eq 'Offline') 'Offline entrypoint returns completed findings with explicit non-live provenance'
    $runDirectory = Split-Path -Parent $output.Report
    $privateDirectory = Split-Path -Parent $output.OperatorReport
    $record = Get-Content -Raw -LiteralPath (Join-Path $runDirectory 'execution-record.json')
    $schema = Join-Path $workspace 'schemas\execution-record.schema.json'
    Check ($record | Test-Json -SchemaFile $schema) 'Execution record conforms to the repository schema'
    Check ((Get-Content -Raw -LiteralPath $output.Report) -notmatch 'PRIVATE-SENTINEL|/subscriptions/') 'Persisted sanitized artifact preserves the privacy boundary'
    Check ((Get-Content -Raw -LiteralPath $output.OperatorReport) -notmatch 'PRIVATE-SENTINEL') 'Persisted private artifact does not become a raw configuration export'
    Check ($description.reportViewer -eq $output.ReportViewer -and (Test-Path -LiteralPath $output.ReportViewer -PathType Leaf) -and
        -not (Test-Path -LiteralPath (Join-Path $runDirectory 'report.html'))) 'Runs and Describe point to the same reusable viewer without writing per-run HTML'
} finally {
    if (Test-Path -LiteralPath $fixturePath) { Remove-Item -LiteralPath $fixturePath }
    if ($runDirectory) { Remove-Item -LiteralPath (Join-Path $runDirectory 'report.json'), (Join-Path $runDirectory 'execution-record.json'); Remove-Item -LiteralPath $runDirectory }
    if ($privateDirectory) { Remove-Item -LiteralPath (Join-Path $privateDirectory 'operator-report.json'); Remove-Item -LiteralPath $privateDirectory }
}
[pscustomobject]@{ Status = 'PASS'; Assertions = $script:checks; AzureCalls = 0; Fixtures = 'synthetic' }
