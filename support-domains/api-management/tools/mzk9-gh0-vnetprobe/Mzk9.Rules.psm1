#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..\vnet-check\ApimVnet.Rules.psm1') -Force

function Field {
    param($Object, [string]$Name)
    if ($Object -is [System.Collections.IDictionary] -and $Object.Contains($Name)) { return $Object[$Name] }
    return $null
}

function Has-Field {
    param($Object, [string]$Name)
    return $Object -is [System.Collections.IDictionary] -and $Object.Contains($Name)
}

function Array-Field {
    param($Object, [string]$Name)
    return (Has-Field $Object $Name) -and $Object[$Name] -is [array]
}

function True-Field {
    param($Object, [string]$Name)
    $value = Field $Object $Name
    return $value -is [bool] -and $value
}

function Evidence-Time {
    param($Value)
    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return [datetimeoffset]$Value.ToUniversalTime()
    }
    if ([string]$Value -notmatch 'T.*(?:Z|[+-]\d{2}:\d{2})$') { return $null }
    $time = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string]$Value, [ref]$time)) { return $time.ToUniversalTime() }
    return $null
}

function Error-Category {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ([string]$Value -in @('ACCESS_DENIED', 'NOT_FOUND', 'THROTTLED', 'UNSUPPORTED_OR_BAD_REQUEST', 'CLI_READ_FAILED',
        'CLI_READ_TIMEOUT', 'INVALID_CLI_JSON', 'PAGING_LINK_NOT_ALLOWED', 'INVALID_INVENTORY_RESPONSE',
        'INVENTORY_LIMIT_EXCEEDED', 'INVENTORY_PAGE_LIMIT_EXCEEDED', 'DUPLICATE_INVENTORY_ITEM', 'CROSS_SUBSCRIPTION_READ_DENIED',
        'RESOURCE_PATH_NOT_ALLOWED', 'READ_ABORTED')) { return [string]$Value }
    return 'UNCLASSIFIED_EVIDENCE_GAP'
}

function Read-Evidence {
    param($Reads)
    return @(
        foreach ($read in @($Reads | Where-Object { $null -ne $_ })) {
            $start = Evidence-Time (Field $read 'startedAt')
            $end = Evidence-Time (Field $read 'completedAt')
            $kind = [string](Field $read 'resourceKind')
            $known = $kind -in @('apim-service', 'subnet', 'virtual-network', 'networkSecurityGroup', 'routeTable',
                'apim-network-status', 'apim-service-recheck', 'application-gateway-recheck', 'gateway-subnet',
                'Microsoft.ApiManagement/service', 'Microsoft.Network/applicationGateways', 'Microsoft.Network/networkInterfaces',
                'Microsoft.Network/publicIPAddresses', 'Microsoft.Network/loadBalancers')
            $status = Field $read 'status'
            @{ source = 'ARM GET'; resourceKind = $(if ($known) { $kind } else { 'Unknown' })
                apiVersion = $(if ((Field $read 'apiVersion') -eq '2024-05-01') { '2024-05-01' } else { $null })
                startedAt = $(if ($null -ne $start) { $start.ToString('o') } else { $null })
                completedAt = $(if ($null -ne $end) { $end.ToString('o') } else { $null })
                status = $(if ($status -eq 'Succeeded') { 'Succeeded' } else { Error-Category $status }) }
        }
    )
}

function Host-Name {
    param($Value, [switch]$Url)
    $text = [string]$Value
    if ($Url) {
        $uri = $null
        if (-not [uri]::TryCreate($text, [System.UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) { return $null }
        $text = $uri.DnsSafeHost
    }
    $text = $text.TrimEnd('.').ToLowerInvariant()
    if ($text.Length -le 253 -and $text -match '^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$') { return $text }
    return $null
}

function Get-Mzk9Endpoints {
    param($Service)
    $properties = Field $Service 'properties'
    $management = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $gateway = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $other = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $records = [ordered]@{}
    $complete = Array-Field $properties 'hostnameConfigurations'
    foreach ($entry in @(
        @{ field = 'managementApiUrl'; type = 'Management'; set = $management },
        @{ field = 'gatewayUrl'; type = 'Proxy'; set = $gateway }, @{ field = 'gatewayRegionalUrl'; type = 'Proxy'; set = $gateway },
        @{ field = 'portalUrl'; type = 'Portal'; set = $other }, @{ field = 'developerPortalUrl'; type = 'DeveloperPortal'; set = $other },
        @{ field = 'scmUrl'; type = 'Scm'; set = $other }, @{ field = 'configurationApiUrl'; type = 'ConfigurationApi'; set = $other }
    )) {
        $value = Field $properties $entry.field
        if ($null -eq $value) { continue }
        $hostName = Host-Name $value -Url
        if ($null -eq $hostName) { $complete = $false; continue }
        $null = $entry.set.Add($hostName)
        $url = ([uri]$value).GetLeftPart([System.UriPartial]::Authority)
        $records["$($entry.type)|$url"] = @{ type = $entry.type; url = $url; origin = 'ARM service URL' }
    }
    foreach ($configuration in @(Field $properties 'hostnameConfigurations' | Where-Object { $null -ne $_ })) {
        $hostName = Host-Name (Field $configuration 'hostName')
        if ($null -eq $hostName) { $complete = $false; continue }
        $type = [string](Field $configuration 'type')
        switch ($type) {
            'Management' { $null = $management.Add($hostName) }
            'Proxy' { $null = $gateway.Add($hostName) }
            { $_ -in @('Portal', 'DeveloperPortal', 'Scm', 'ConfigurationApi') } { $null = $other.Add($hostName) }
            default { $complete = $false; $type = 'Other' }
        }
        $origin = switch (Field $configuration 'certificateSource') {
            'BuiltIn' { 'Built-in hostname' }
            { $_ -in @('Custom', 'KeyVault', 'Managed') } { 'Custom hostname' }
            default { 'Configured hostname' }
        }
        $url = "https://$hostName"
        $key = "$type|$url"
        if (-not $records.Contains($key) -or $origin -ne 'Configured hostname') {
            $records[$key] = @{ type = $type; url = $url; origin = $origin }
        }
    }
    foreach ($location in @(Field $properties 'additionalLocations' | Where-Object { $null -ne $_ })) {
        $hostName = Host-Name (Field $location 'gatewayRegionalUrl') -Url
        if ($null -ne $hostName) {
            $null = $gateway.Add($hostName)
            $url = ([uri](Field $location 'gatewayRegionalUrl')).GetLeftPart([System.UriPartial]::Authority)
            $records["Proxy|$url"] = @{ type = 'Proxy'; url = $url; origin = 'ARM regional URL'; location = Field $location 'location' }
        }
    }
    $addresses = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($location in @($properties) + @(Field $properties 'additionalLocations' | Where-Object { $null -ne $_ })) {
        foreach ($fieldName in @('privateIPAddresses', 'publicIPAddresses')) {
            foreach ($address in @(Get-Mzk9IpAddresses $location $fieldName)) { $null = $addresses.Add($address) }
        }
    }
    $complete = $complete -and $management.Count -gt 0 -and $gateway.Count -gt 0
    return @{ management = @($management); gateway = @($gateway); other = @($other); addresses = @($addresses)
        complete = $complete; records = @($records.Values) }
}

function Get-Mzk9IpAddresses {
    param($Properties, [string]$FieldName)
    foreach ($value in @(Field $Properties $FieldName | Where-Object { $null -ne $_ })) {
        $ip = $null
        if ([System.Net.IPAddress]::TryParse([string]$value, [ref]$ip)) { $ip.ToString() }
    }
}

function Test-Mzk9TrustedPrefixes {
    param([object[]]$Prefixes)
    foreach ($prefix in $Prefixes) {
        $parts = ([string]$prefix).Split('/')
        $ip = $null
        $bits = 0
        if ($parts.Count -gt 2 -or -not [System.Net.IPAddress]::TryParse($parts[0], [ref]$ip) -or
            ($parts.Count -eq 2 -and (-not [int]::TryParse($parts[1], [ref]$bits) -or
                $bits -le 0 -or $bits -gt $ip.GetAddressBytes().Length * 8))) { throw 'INVALID_TRUSTED_PREFIX' }
    }
}

function Get-Mzk9NsgBoundary {
    [CmdletBinding()]
    param($Nsg, [int]$Port, [object[]]$SubnetPrefixes = @(), [object[]]$TrustedPrefixes = @())
    Test-Mzk9TrustedPrefixes $TrustedPrefixes
    $result = @{
        port = $Port; status = 'Unknown'; reason = 'MissingNsgOrSubnetEvidence'; terminalPriority = $null
        outsideDeclaredSources = 0; ambiguousRules = 0; ruleEvidence = @(); ruleResults = $null
        scope = 'Configured subnet NSG, inbound TCP new-flow permissions only; not routing, hostname filtering, established flows, or resource isolation.'
        trustedSourceBasis = 'Explicit customer-declared limited IP ranges only; private IPs and resource ownership do not establish trust.'
    }
    $properties = Field $Nsg 'properties'
    if ($SubnetPrefixes.Count -eq 0 -or -not (Has-Field $properties 'securityRules') -or
        -not (Has-Field $properties 'defaultSecurityRules') -or
        -not (Array-Field $properties 'securityRules') -or -not (Array-Field $properties 'defaultSecurityRules')) { return $result }
    $rules = @(@(Field $properties 'securityRules') + @(Field $properties 'defaultSecurityRules') |
        Sort-Object { Field (Field $_ 'properties') 'priority' })
    $priorities = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($rule in $rules) {
        $p = Field $rule 'properties'
        $priority = 0
        if (-not [int]::TryParse([string](Field $p 'priority'), [ref]$priority) -or $priority -lt 100 -or $priority -gt 65500 -or
            (Field $p 'direction') -notin @('Inbound', 'Outbound') -or (Field $p 'access') -notin @('Allow', 'Deny') -or
            (Field $p 'protocol') -notin @('*', 'Tcp', 'Udp', 'Icmp', 'Esp', 'Ah')) {
            $result.reason = 'MalformedRuleEvidence'; return $result
        }
        if ((Field $p 'direction') -eq 'Inbound' -and -not $priorities.Add($priority)) {
            $result.reason = 'DuplicateInboundPriority'; return $result
        }
    }
    $terminalDeny = $false
    $ruleResults = [System.Collections.Generic.List[object]]::new()
    foreach ($rule in $rules) {
        $p = Field $rule 'properties'
        if ((Field $p 'direction') -ne 'Inbound' -or (Field $p 'protocol') -notin @('*', 'Tcp')) { continue }
        $ports = Test-PortSet @(Get-Selectors $p 'destinationPortRange' 'destinationPortRanges') $Port
        if ($ports -eq 'No') { continue }
        $destinations = @(Get-Selectors $p 'destinationAddressPrefix' 'destinationAddressPrefixes')
        $destinationMatches = @(
            foreach ($prefix in $SubnetPrefixes) {
                $matches = @($destinations | ForEach-Object {
                    if ($_ -in @('*', 'VirtualNetwork')) { 'Yes' } else { Test-AddressSelector ([string]$_) ([string]$prefix) }
                })
                if ('Yes' -in $matches) { 'Yes' } elseif ($matches.Count -gt 0 -and 'Unknown' -notin $matches) { 'No' } else { 'Unknown' }
            }
        )
        if (@($destinationMatches | Where-Object { $_ -ne 'No' }).Count -eq 0) { continue }
        $sources = @(Get-Selectors $p 'sourceAddressPrefix' 'sourceAddressPrefixes' | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        $sourcePorts = @(Get-Selectors $p 'sourcePortRange' 'sourcePortRanges')
        $hasAsg = @(Field $p 'sourceApplicationSecurityGroups' | Where-Object { $null -ne $_ }).Count -gt 0 -or
            @(Field $p 'destinationApplicationSecurityGroups' | Where-Object { $null -ne $_ }).Count -gt 0
        $finding = @{ priority = Field $p 'priority'; status = 'Unknown'; reason = 'UnresolvedSourceOrRuleCoverage' }
        $ruleResults.Add($finding)
        if ((Field $p 'access') -eq 'Deny') {
            if ($ports -eq 'Yes' -and $sources.Count -gt 0 -and 'Yes' -in $destinationMatches -and -not $hasAsg) {
                $finding.status = 'Met'; $finding.reason = 'RestrictsMatchingTraffic'
            }
            if ($finding.status -eq 'Met' -and '*' -in $sources -and @($destinationMatches | Where-Object { $_ -ne 'Yes' }).Count -eq 0 -and
                ('*' -in $sourcePorts -or '0-65535' -in $sourcePorts)) {
                $terminalDeny = $true
                $result.terminalPriority = Field $p 'priority'
                $finding.reason = 'DeniesAllRemainingTraffic'
                break
            }
            continue
        }
        if ($ports -eq 'Unknown' -or $sources.Count -eq 0 -or $hasAsg) { $result.ambiguousRules++; continue }
        $finding.status = 'NotApplicable'; $finding.reason = 'DeniedByEarlierRule'
        foreach ($source in $sources) {
            $approved = $Port -eq 3443 -and [string]$source -match '^ApiManagement(?:\.[A-Za-z0-9]+)?$'
            if (-not $approved) {
                $approved = @($TrustedPrefixes | Where-Object { (Test-AddressSelector ([string]$_) ([string]$source)) -eq 'Yes' }).Count -gt 0
            }
            if ($approved) {
                if ($finding.status -eq 'NotApplicable') {
                    if ('Yes' -in $destinationMatches) { $finding.status = 'Met'; $finding.reason = 'AllowedSourceMatchesCriterion' }
                    else { $finding.status = 'Unknown'; $finding.reason = 'UnresolvedSourceOrRuleCoverage' }
                }
                continue
            }
            $evidence = $null
            $verdict = Get-NsgFlowVerdict -Nsg $Nsg -Direction Inbound -Source ([string]$source) -Destination VirtualNetwork `
                -Port $Port -Protocol Tcp -Evidence ([ref]$evidence) -SubnetPrefixes $SubnetPrefixes
            if ($verdict -eq 'Fail') { continue }
            if ($verdict -eq 'Pass' -and $source -in @('*', 'Internet', '0.0.0.0/0', '::/0')) {
                $result.outsideDeclaredSources++
                $result.ruleEvidence += @{ priority = Field $p 'priority'; sourceKind = 'BroadSourceSelector'; verdict = 'AllowedOutsideLimitedSourceBoundary' }
                if ($evidence.priority -eq $finding.priority) {
                    $finding.status = 'NotMet'; $finding.reason = 'AllowedOutsideLimitedSourceBoundary'
                } elseif ($finding.status -ne 'NotMet') {
                    $finding.status = 'Unknown'; $finding.reason = 'UnresolvedSourceOrRuleCoverage'
                }
            } else {
                $result.ambiguousRules++
                $result.ruleEvidence += @{ priority = Field $p 'priority'; sourceKind = 'UnresolvedSourceSelector'; verdict = 'Unknown' }
                if ($finding.status -ne 'NotMet') { $finding.status = 'Unknown'; $finding.reason = 'UnresolvedSourceOrRuleCoverage' }
            }
        }
    }
    if ($result.outsideDeclaredSources -gt 0) {
        $result.status = 'NotMet'; $result.reason = 'BroadInboundPermissionsOutsideLimitedSourceBoundary'
    } elseif ($result.ambiguousRules -gt 0) {
        $result.reason = 'UnresolvedSourceOrRuleCoverage'
    } elseif ($terminalDeny) {
        $result.status = 'Met'; $result.reason = 'OnlyDeclaredSourcesOrApiManagement3443PrecedeDenyAll'
    } else { $result.reason = 'NoCompleteDenyBoundaryEvidence' }
    $result.ruleResults = $ruleResults.ToArray()
    return $result
}

function Reference-Item {
    param([object[]]$Items, $Reference)
    $id = Field $Reference 'id'
    if ([string]::IsNullOrWhiteSpace([string]$id)) { return $null }
    $matches = @($Items | Where-Object { (Field $_ 'id') -eq $id })
    if ($matches.Count -eq 1) { return $matches[0] }
    return $null
}

function Get-Mzk9ProxyPaths {
    [CmdletBinding()]
    param([object[]]$Gateways, [Parameter(Mandatory)]$Endpoints)
    $paths = [System.Collections.Generic.List[object]]::new()
    $gatewayIndex = 0
    foreach ($gateway in $Gateways) {
        $gatewayIndex++
        $p = Field $gateway 'properties'
        if (-not (Has-Field $p 'httpListeners') -or -not (Has-Field $p 'requestRoutingRules')) {
            $paths.Add(@{ proxyIndex = $gatewayIndex; status = 'Unknown'; reason = 'MissingListenerOrRoutingEvidence'; scope = 'Application Gateway configuration'; backendPort = $null; admission = 'Unknown' })
            continue
        }
        if (@(Field $p 'listeners' | Where-Object { $null -ne $_ }).Count -gt 0 -or
            @(Field $p 'routingRules' | Where-Object { $null -ne $_ }).Count -gt 0) {
            $paths.Add(@{ proxyIndex = $gatewayIndex; status = 'Unknown'; reason = 'Layer4RoutingNotEvaluated'; scope = 'Application Gateway TCP/TLS configuration'; backendPort = $null; admission = 'NotLayer7' })
        }
        $httpListeners = @(Field $p 'httpListeners' | Where-Object { $null -ne $_ })
        $routeIndex = 0
        foreach ($rule in @(Field $p 'requestRoutingRules' | Where-Object { $null -ne $_ })) {
            $routeIndex++
            $rp = Field $rule 'properties'
            $listener = Reference-Item $httpListeners (Field $rp 'httpListener')
            $lp = Field $listener 'properties'
            $frontend = Reference-Item @(Field $p 'frontendIPConfigurations') (Field $lp 'frontendIPConfiguration')
            $fp = Field $frontend 'properties'
            $public = -not [string]::IsNullOrWhiteSpace([string](Field (Field $fp 'publicIPAddress') 'id'))
            $privateIp = $null
            $privateOnly = -not $public -and [System.Net.IPAddress]::TryParse([string](Field $fp 'privateIPAddress'), [ref]$privateIp)
            $hosts = @(@(Field $lp 'hostNames') + @(Field $lp 'hostName') | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
            $admission = if ($hosts.Count -eq 0) { 'CatchAll' }
                elseif (@($hosts | Where-Object { [string]$_ -match '\*|\?' }).Count -gt 0) { 'Wildcard' }
                elseif (@($hosts | Where-Object { (Host-Name $_) -notin $Endpoints.gateway }).Count -eq 0) { 'GatewayOnly' }
                else { 'ManagementOrOther' }
            $bindings = [System.Collections.Generic.List[object]]::new()
            if ((Field $rp 'ruleType') -eq 'PathBasedRouting') {
                $map = Reference-Item @(Field $p 'urlPathMaps') (Field $rp 'urlPathMap')
                $mp = Field $map 'properties'
                $bindings.Add(@{ pool = Field $mp 'defaultBackendAddressPool'; settings = Field $mp 'defaultBackendHttpSettings'; rewrite = Field $mp 'defaultRewriteRuleSet'; redirect = Field $mp 'defaultRedirectConfiguration' })
                foreach ($pathRule in @(Field $mp 'pathRules' | Where-Object { $null -ne $_ })) {
                    $pp = Field $pathRule 'properties'
                    $bindings.Add(@{ pool = Field $pp 'backendAddressPool'; settings = Field $pp 'backendHttpSettings'; rewrite = Field $pp 'rewriteRuleSet'; redirect = Field $pp 'redirectConfiguration' })
                }
            } else {
                $bindings.Add(@{ pool = Field $rp 'backendAddressPool'; settings = Field $rp 'backendHttpSettings'; rewrite = Field $rp 'rewriteRuleSet'; redirect = Field $rp 'redirectConfiguration' })
            }
            $bindingIndex = 0
            foreach ($binding in $bindings) {
                $bindingIndex++
                $pool = Reference-Item @(Field $p 'backendAddressPools') $binding.pool
                $settings = Reference-Item @(Field $p 'backendHttpSettingsCollection') $binding.settings
                $sp = Field $settings 'properties'
                $port = 0
                $validPort = [int]::TryParse([string](Field $sp 'port'), [ref]$port) -and $port -gt 0 -and $port -le 65535
                $poolProperties = Field $pool 'properties'
                $addresses = @(Field $poolProperties 'backendAddresses' | Where-Object { $null -ne $_ })
                $targets = @(
                    foreach ($address in @($addresses | Where-Object { $null -ne $_ })) {
                        $hostName = Host-Name (Field $address 'fqdn')
                        $ip = $null
                        if ($hostName -in $Endpoints.management -or $hostName -in $Endpoints.other) { 'NonGateway' }
                        elseif ($hostName -in $Endpoints.gateway) { 'Gateway' }
                        elseif ([System.Net.IPAddress]::TryParse([string](Field $address 'ipAddress'), [ref]$ip) -and $ip.ToString() -in $Endpoints.addresses) { 'SharedApimIp' }
                        else { 'UnresolvedTarget' }
                    }
                )
                $path = @{
                    proxyIndex = $gatewayIndex; routeIndex = $routeIndex; bindingIndex = $bindingIndex
                    listenerIndex = 1 + [array]::IndexOf($httpListeners, $listener)
                    status = 'Unknown'; reason = 'IncompleteOrUnresolvedProxyPath'; backendPort = $(if ($validPort) { $port } else { $null })
                    admission = $admission; publicFrontendConfigured = $public; targetKinds = $targets
                    scope = 'One collected listener/routing/backend binding only; not listener precedence, live reachability, all proxies, or historical routing.'
                }
                if ($privateOnly) { $path.status = 'NotApplicable'; $path.reason = 'PrivateListenerOnlyAtThisBinding' }
                elseif ($null -eq $listener -or $null -eq $frontend -or -not $public -or
                    $null -eq $pool -or $null -eq $settings -or -not (Array-Field $poolProperties 'backendAddresses') -or -not $validPort -or
                    (Field $lp 'protocol') -notin @('Http', 'Https') -or (Field $sp 'protocol') -notin @('Http', 'Https')) { }
                elseif ($targets.Count -eq 0) { $path.status = 'NotApplicable'; $path.reason = 'EmptyConfiguredBackendPool' }
                elseif ($port -notin @(443, 3443)) { $path.status = 'NotApplicable'; $path.reason = 'OutsideDocumentedBackendPorts' }
                elseif (@($targets | Where-Object { $_ -ne 'UnresolvedTarget' }).Count -eq 0) { $path.reason = 'NoDirectApimMatchDnsOrTransitUnverified' }
                elseif ($null -ne $binding.redirect) { $path.reason = 'RedirectChainNotEvaluated' }
                elseif ($null -ne $binding.rewrite -or $null -ne (Field $rp 'rewriteRuleSet')) { $path.reason = 'HostRewriteRequiresSeparateEvaluation' }
                elseif ($port -eq 3443) { $path.status = 'NotMet'; $path.reason = 'PublicBindingConfiguredToApimManagementPort' }
                else {
                    $override = Host-Name (Field $sp 'hostName')
                    $pick = Field $sp 'pickHostNameFromBackendAddress'
                    $passThrough = $pick -is [bool] -and -not $pick -and [string]::IsNullOrWhiteSpace([string](Field $sp 'hostName'))
                    if ($override -in $Endpoints.management -or $override -in $Endpoints.other -or
                        ($pick -eq $true -and 'NonGateway' -in $targets)) {
                        $path.status = 'NotMet'; $path.reason = 'PublicBindingConfiguredWithNonGatewayBackendHost'
                    } elseif ($passThrough -and $admission -in @('CatchAll', 'ManagementOrOther') -and
                        $Endpoints.management.Count -gt 0 -and @($targets | Where-Object { $_ -ne 'UnresolvedTarget' }).Count -gt 0) {
                        $path.status = 'NotMet'; $path.reason = 'PublicBindingCanForwardManagementHostHeader'
                    } elseif ($admission -eq 'GatewayOnly' -and $Endpoints.complete -and
                        'UnresolvedTarget' -notin $targets -and 'NonGateway' -notin $targets -and ($override -in $Endpoints.gateway -or $passThrough -or
                            ($pick -eq $true -and @($targets | Where-Object { $_ -ne 'Gateway' }).Count -eq 0))) {
                        $path.status = 'Met'; $path.reason = 'GatewayOnlyAtThisCollectedBinding'
                    } else { $path.reason = 'WildcardCatchAllOrHostSelectionUnverified' }
                }
                $paths.Add($path)
            }
        }
    }
    return ,$paths.ToArray()
}

function Get-Mzk9IpCandidates {
    param($Network, [string]$PeerIp)
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($PeerIp, [ref]$ip)) { throw 'INVALID_SOURCE_IP' }
    $normalized = $ip.ToString()
    $candidates = [System.Collections.Generic.List[object]]::new()
    $publicIds = @(
        foreach ($resource in @(Field (Field $Network 'publicIPAddresses') 'items' | Where-Object { $null -ne $_ })) {
            $address = $null
            if ([System.Net.IPAddress]::TryParse([string](Field (Field $resource 'properties') 'ipAddress'), [ref]$address) -and $address.ToString() -eq $normalized) {
                $candidates.Add(@{ type = 'publicIPAddresses'; resourceId = Field $resource 'id'; basis = 'ConfiguredAddressMatch' })
                Field $resource 'id'
            }
        }
    )
    foreach ($type in @('applicationGateways', 'networkInterfaces', 'loadBalancers')) {
        foreach ($resource in @(Field (Field $Network $type) 'items' | Where-Object { $null -ne $_ })) {
            $p = Field $resource 'properties'
            $configurations = if ($type -eq 'networkInterfaces') { Field $p 'ipConfigurations' } else { Field $p 'frontendIPConfigurations' }
            foreach ($configuration in @($configurations | Where-Object { $null -ne $_ })) {
                $cp = Field $configuration 'properties'
                $address = $null
                $exact = [System.Net.IPAddress]::TryParse([string](Field $cp 'privateIPAddress'), [ref]$address) -and $address.ToString() -eq $normalized
                if ($exact -or (Field (Field $cp 'publicIPAddress') 'id') -in $publicIds) {
                    $candidates.Add(@{ type = $type; resourceId = Field $resource 'id'; basis = 'ConfiguredAddressOrPublicIpReferenceMatch' })
                }
            }
        }
    }
    foreach ($entry in @(Field $Network 'gatewaySubnets' | Where-Object { $null -ne $_ })) {
        $p = Field (Field $entry 'resource') 'properties'
        foreach ($prefix in @(@(Field $p 'addressPrefix') + @(Field $p 'addressPrefixes') | Where-Object { $null -ne $_ })) {
            if ((Test-AddressSelector ([string]$prefix) $normalized) -eq 'Yes') {
                $candidates.Add(@{ type = 'applicationGateways'; resourceId = Field $entry 'gatewayId'; basis = 'SubnetMembershipOnlyNotAddressOwnership' })
            }
        }
    }
    return ,$candidates.ToArray()
}

function Get-Mzk9TrafficGateways {
    param($Network, [object[]]$Observations, [object[]]$Paths)
    $matches = @($Observations | ForEach-Object { $_.candidates } | Where-Object type -eq 'applicationGateways')
    if ($matches.Count -eq 0) { return }
    $index = 0
    foreach ($gateway in @(Field (Field $Network 'applicationGateways') 'items' | Where-Object { $null -ne $_ })) {
        $index++
        $id = Field $gateway 'id'
        if (-not $id) { continue }
        $basis = @($matches | Where-Object resourceId -eq $id | ForEach-Object basis | Sort-Object -Unique)
        if ($basis.Count -eq 0) { continue }
        $p = Field $gateway 'properties'
        @{
            name = ($id -split '/')[-1]; matchBasis = $basis
            listeners = @(
                foreach ($kind in @('httpListeners', 'listeners')) {
                    $listenerIndex = 0
                    foreach ($listener in @(Field $p $kind | Where-Object { $null -ne $_ })) {
                        $listenerIndex++
                        $lp = Field $listener 'properties'
                        $frontend = Reference-Item @(Field $p 'frontendPorts') (Field $lp 'frontendPort')
                        @{
                            name = $(if (Field $listener 'name') { Field $listener 'name' } else { ((Field $listener 'id') -split '/')[-1] })
                            protocol = Field $lp 'protocol'
                            frontendPort = Field (Field $frontend 'properties') 'port'
                            backendPorts = @(
                                if ($kind -eq 'httpListeners') {
                                    $Paths | Where-Object { $_.proxyIndex -eq $index -and (Field $_ 'listenerIndex') -eq $listenerIndex -and $null -ne $_.backendPort } |
                                        ForEach-Object backendPort | Sort-Object -Unique
                                }
                            )
                        }
                    }
                }
            )
        }
    }
}

function Get-Mzk9ServiceDigest {
    param($Service)
    $p = Field $Service 'properties'
    $configuration = [ordered]@{
        sku = Field $Service 'sku'; location = Field $Service 'location'
        platformVersion = Field $p 'platformVersion'; provisioningState = Field $p 'provisioningState'
        virtualNetworkType = Field $p 'virtualNetworkType'; virtualNetworkConfiguration = Field $p 'virtualNetworkConfiguration'
        publicNetworkAccess = Field $p 'publicNetworkAccess'
        endpoints = Get-Mzk9Endpoints $Service
        locations = @(
            foreach ($location in @(Field $p 'additionalLocations' | Where-Object { $null -ne $_ })) {
                @{ location = Field $location 'location'; sku = Field $location 'sku'; subnet = Field $location 'virtualNetworkConfiguration'
                    platformVersion = Field $location 'platformVersion'; publicIps = Field $location 'publicIPAddresses'; privateIps = Field $location 'privateIPAddresses' }
            }
        )
    }
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes(($configuration | ConvertTo-Json -Depth 20 -Compress)))).ToLowerInvariant()
}

function Get-Mzk9GatewayDigest {
    param($Gateway)
    $p = Field $Gateway 'properties'
    $configuration = [ordered]@{}
    $fields = @{
        frontendIPConfigurations = @('privateIPAddress', 'publicIPAddress')
        frontendPorts = @('port')
        httpListeners = @('hostName', 'hostNames', 'protocol', 'frontendIPConfiguration', 'frontendPort')
        requestRoutingRules = @('ruleType', 'httpListener', 'backendAddressPool', 'backendHttpSettings', 'urlPathMap', 'rewriteRuleSet', 'redirectConfiguration')
        backendAddressPools = @('backendAddresses')
        backendHttpSettingsCollection = @('port', 'protocol', 'hostName', 'pickHostNameFromBackendAddress')
        listeners = @('protocol', 'frontendIPConfiguration', 'frontendPort')
        routingRules = @('listener', 'backendAddressPool', 'backendSettings')
    }
    foreach ($type in @($fields.Keys | Sort-Object)) {
        $configuration[$type] = @(
            foreach ($item in @(Field $p $type | Where-Object { $null -ne $_ })) {
                $projection = [ordered]@{ id = Field $item 'id' }
                foreach ($name in $fields[$type]) { $projection[$name] = Field (Field $item 'properties') $name }
                $projection
            }
        )
    }
    $configuration.urlPathMaps = @(
        foreach ($map in @(Field $p 'urlPathMaps' | Where-Object { $null -ne $_ })) {
            $mp = Field $map 'properties'
            @{ id = Field $map 'id'; pool = Field $mp 'defaultBackendAddressPool'; settings = Field $mp 'defaultBackendHttpSettings'
                rewrite = Field $mp 'defaultRewriteRuleSet'; redirect = Field $mp 'defaultRedirectConfiguration'
                pathRules = @(
                    foreach ($rule in @(Field $mp 'pathRules' | Where-Object { $null -ne $_ })) {
                        $rp = Field $rule 'properties'
                        @{ id = Field $rule 'id'; pool = Field $rp 'backendAddressPool'; settings = Field $rp 'backendHttpSettings'
                            rewrite = Field $rp 'rewriteRuleSet'; redirect = Field $rp 'redirectConfiguration' }
                    }
                ) }
        }
    )
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes(($configuration | ConvertTo-Json -Depth 20 -Compress)))).ToLowerInvariant()
}

function Invoke-Mzk9Assessment {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Snapshot, $Supplement = $null, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    if ((Field $Snapshot 'schemaVersion') -ne 1 -or -not (Array-Field $Snapshot 'services') -or
        $null -eq (Evidence-Time (Field $Snapshot 'capturedAt'))) { throw 'INVALID_PROBE_SNAPSHOT' }
    $criteria = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'criteria.json') | ConvertFrom-Json -AsHashtable
    if ($null -ne $Supplement -and ((Field $Supplement 'schemaVersion') -ne 1 -or -not (Array-Field $Supplement 'services'))) {
        throw 'INVALID_SUPPLEMENT'
    }
    foreach ($extra in @(Field $Supplement 'services' | Where-Object { $null -ne $_ })) {
        if ((Field $extra 'resourceId') -notin @($Snapshot.services | ForEach-Object { Field $_ 'resourceId' })) { throw 'SUPPLEMENT_TARGET_NOT_IN_SCOPE' }
        if (@($extra.Keys | Where-Object { $_ -notin @('resourceId', 'trustedIpRanges', 'advisoryListing', 'sourceObservations') }).Count -gt 0) { throw 'INVALID_SUPPLEMENT' }
    }
    $report = [ordered]@{
        schemaVersion = 1; tool = $criteria.tool; version = $criteria.version; advisory = 'MZK9-GH0'
        capturedAt = (Evidence-Time (Field $Snapshot 'capturedAt')).ToString('o'); assessedAt = $Now.ToUniversalTime().ToString('o')
        assessmentMode = 'Offline'; source = 'Untrusted offline snapshot; not live Azure evidence'
        problemDefinition = 'Inspect documented network-isolation components, independently of advisory listing and historical exposure.'
        diagnosis = 'Configuration evidence and scoped component checks only.'
        rootCauseAnalysis = @{ confidence = 'undetermined'; statement = 'No conclusion about unauthorized access, historical exposure, compromise, or blanket safety.' }
        sources = $criteria.sources
        discovery = @{ complete = True-Field (Field $Snapshot 'inventory') 'complete'
            scope = $(if ((Field $Snapshot 'collectionScope') -in @('AuthorizedSubscription', 'ExplicitTargets')) { Field $Snapshot 'collectionScope' } else { 'OfflineDeclaredSubsetUnverified' })
            errorCategory = Error-Category (Field (Field $Snapshot 'inventory') 'errorCategory')
            assessedAllCandidates = True-Field $Snapshot 'assessedAllCandidates'
            assessedCount = @($Snapshot.services).Count
            reads = @(Read-Evidence (Field (Field $Snapshot 'inventory') 'reads')) }
        services = @(); limitations = @(
            $criteria.advisory.historicalRequirement,
            'Trusted ranges are declarations, not verified identities. No automatic trust from private addresses, NSG names, resource ownership, or proxy presence.',
            'A subnet NSG cannot distinguish gateway from direct-management hostnames sharing TCP 443.',
            'Proxy checks cover collected direct Application Gateway bindings only. DNS aliases, NAT/NVAs, Front Door, other subscriptions, rewrites, and Layer 4/transit paths can remain unknown.',
            'Gateway/client-IP logs do not establish direct-management activity; no log match does not establish absence.',
            'Read intervals and rechecks do not establish an atomic snapshot or historical configuration.',
            'No endpoint traffic, scanning, authentication attempts, policy/secret reads, key rotation, or network changes are performed.',
            'A public platform-managed VIP or publicNetworkAccess value alone is not an advisory disposition.',
            'Use the customer Service Health advisory for the current bulletin and Impacted Resources; no internal talking-points links are distributed.'
        )
    }
    $captureTime = Evidence-Time $Snapshot.capturedAt
    $report.freshness = @{
        status = $(if ($captureTime -gt $Now.AddMinutes(5)) { 'Unknown' } elseif ($captureTime -lt $Now.AddMinutes(-30)) { 'Stale' } else { 'Within30Minutes' })
        scope = 'Reported snapshot time only; individual read times may differ or be unavailable.'
    }
    $private = [System.Collections.Generic.List[object]]::new()
    $results = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($entry in $Snapshot.services) {
        $index++
        $id = [string](Field $entry 'resourceId')
        if ($id -notmatch '^/subscriptions/[0-9a-f-]{36}/resourceGroups/[A-Za-z0-9_.()-]+/providers/Microsoft\.ApiManagement/service/[A-Za-z0-9-]+$') { throw 'INVALID_PROBE_TARGET' }
        $serviceSnapshot = Field $entry 'snapshot'
        $service = Field $serviceSnapshot 'service'
        if ($null -ne $service -and [string](Field $service 'id') -ne $id) { throw 'SERVICE_RESPONSE_SCOPE_MISMATCH' }
        $p = Field $service 'properties'
        $sku = [string](Field (Field $service 'sku') 'name')
        $mode = [string](Field $p 'virtualNetworkType')
        $supplements = @(Field $Supplement 'services' | Where-Object { (Field $_ 'resourceId') -eq $id })
        if ($supplements.Count -gt 1) { throw 'DUPLICATE_SUPPLEMENT_TARGET' }
        $extra = if ($supplements.Count -eq 1) { $supplements[0] } else { $null }
        $trusted = @(Field $extra 'trustedIpRanges' | Where-Object { $null -ne $_ })
        Test-Mzk9TrustedPrefixes $trusted
        $endpoints = Get-Mzk9Endpoints $service
        $drift = $false
        $closing = Field $entry 'closingService'
        if ($null -ne $closing) {
            if ([string](Field $closing 'id') -ne $id) { throw 'SERVICE_RESPONSE_SCOPE_MISMATCH' }
            $drift = (Get-Mzk9ServiceDigest $service) -ne (Get-Mzk9ServiceDigest $closing)
        }
        $classification = if ($sku -in $criteria.advisory.classicSkus) { 'Classic' }
            elseif ($sku -in $criteria.advisory.excludedSkus) { 'ExcludedByCurrentAdvisory' } else { 'Unknown' }
        $result = @{
            index = $index; sku = $(if ($classification -ne 'Unknown') { $sku } else { $null }); skuClassification = $classification
            platformVersion = Field $p 'platformVersion'; platformEvidence = $(if (Has-Field $p 'platformVersion') { 'Observed' } else { 'Unknown' })
            provisioningState = $(if ((Field $p 'provisioningState') -in @('Succeeded', 'Updating', 'Activating', 'Failed', 'Deleting')) { Field $p 'provisioningState' } else { 'Unknown' })
            networkMode = $(if ($mode -in @('None', 'Internal', 'External')) { $mode } else { $null })
            publicNetworkAccess = @{ status = $(if ((Field $p 'publicNetworkAccess') -in @('Enabled', 'Disabled')) { 'Observed' } else { 'Unknown' })
                value = $(if ((Field $p 'publicNetworkAccess') -in @('Enabled', 'Disabled')) { Field $p 'publicNetworkAccess' } else { $null }); scope = 'Service property; applicability is not inferred.' }
            endpoints = @{ managementHostCount = $endpoints.management.Count; gatewayHostCount = $endpoints.gateway.Count; complete = $endpoints.complete }
            vnetCriterion = @{ status = 'Unknown'; scope = 'Captured injection configuration only'; reason = 'MissingOrUnsupportedConfiguration' }
            currentIsolationCriterion = @{ status = 'Unknown'; scope = 'Complete documented criterion, not just NSG or proxy components'; reason = 'EndToEndIsolationNotEstablished' }
            advisoryListing = @{ status = 'Unverified'; source = 'Customer Service Health Impacted Resources'; observedAt = $null }
            historicalExposure = @{ status = 'Unknown'; reason = 'NoVerifiedPre19NovemberConfigurationHistory'; compromise = 'NotAssessed' }
            consistency = @{ apimDriftDetected = $drift; rechecked = $null -ne $closing; crossResourceConsistency = 'Unverified' }
            evidence = @{ source = 'Snapshot service and per-region ARM-shaped configuration'
                reads = @(Read-Evidence (Field (Field $serviceSnapshot 'collectionEvidence') 'reads'))
                closingReads = @(Read-Evidence (Field $entry 'closingEvidence'))
                readError = Error-Category (Field $entry 'readError'); closingError = Error-Category (Field $entry 'closingError') }
            regions = @(); proxyPaths = @(); sourceObservations = @()
            sourceTrafficEvidence = @{ status = 'Unknown'; reason = 'NoSufficientExistingTrafficEvidence'; managementActivity = 'NotEstablished' }
        }
        if ($classification -eq 'ExcludedByCurrentAdvisory') {
            $result.vnetCriterion.status = 'NotApplicable'; $result.vnetCriterion.reason = 'TierExcludedByCurrentAdvisory'
            $result.currentIsolationCriterion.status = 'NotApplicable'; $result.currentIsolationCriterion.reason = 'TierExcludedByCurrentAdvisory'
        } elseif ($classification -eq 'Classic' -and $mode -eq 'None') {
            $result.vnetCriterion.status = 'NotMet'; $result.vnetCriterion.reason = 'NotVnetInjectedInCapturedConfiguration'
            $result.currentIsolationCriterion.status = 'NotMet'; $result.currentIsolationCriterion.reason = 'CapturedConfigurationDoesNotMeetVnetClauseNotProofOfHistoricalAccess'
        } elseif ($classification -eq 'Classic' -and $sku -in @('Developer', 'Premium') -and $mode -in @('Internal', 'External')) {
            $locations = @(@{ location = Field $service 'location'; network = Field $p 'virtualNetworkConfiguration'; platform = Field $p 'platformVersion' })
            foreach ($location in @(Field $p 'additionalLocations' | Where-Object { $null -ne $_ })) {
                $locations += @{ location = Field $location 'location'; network = Field $location 'virtualNetworkConfiguration'; platform = Field $location 'platformVersion' }
            }
            $allReferences = (Has-Field $p 'additionalLocations') -and
                ($null -eq $p['additionalLocations'] -or (Array-Field $p 'additionalLocations'))
            $regionIndex = 0
            foreach ($location in $locations) {
                $regionIndex++
                $subnetId = [string](Field $location.network 'subnetResourceId')
                $serviceSubscription = ($id -split '/')[2]
                if ($subnetId -notmatch "^/subscriptions/$([regex]::Escape($serviceSubscription))/resourceGroups/[A-Za-z0-9_.()-]+/providers/Microsoft\.Network/virtualNetworks/[A-Za-z0-9_.-]+/subnets/[A-Za-z0-9_.-]+$") { $allReferences = $false }
                $matches = @(Field $serviceSnapshot 'regions' | Where-Object { (Field $_ 'location') -eq $location.location -and (Field (Field $_ 'subnet') 'id') -eq $subnetId })
                $region = if ($matches.Count -eq 1) { $matches[0] } else { $null }
                $subnet = Field $region 'subnet'
                $subnetProperties = Field $subnet 'properties'
                $prefixes = @(@(Field $subnetProperties 'addressPrefix') + @(Field $subnetProperties 'addressPrefixes') | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                $checks = @(foreach ($port in @(443, 3443)) {
                    Get-Mzk9NsgBoundary -Nsg (Field $region 'networkSecurityGroup') -Port $port -SubnetPrefixes $prefixes -TrustedPrefixes $trusted
                })
                foreach ($check in $checks) {
                    $check.dataSource = 'Subnet NSG configuration in the input snapshot'
                    $nsgReads = @(Read-Evidence (Field $region 'readEvidence') | Where-Object resourceKind -eq 'networkSecurityGroup')
                    $check.readEvidence = $nsgReads
                    $time = if ($nsgReads.Count -eq 1) { Evidence-Time $nsgReads[0].completedAt } else { Evidence-Time (Field $serviceSnapshot 'capturedAt') }
                    $check.observedAt = $(if ($null -ne $time) { $time.ToString('o') } else { $null })
                    $check.timeBasis = $(if ($nsgReads.Count -eq 1 -and $null -ne $time) { 'Recorded NSG read completion UTC' }
                        elseif ($null -ne $time) { 'Reported snapshot capture; per-NSG read timestamp unavailable' } else { 'Unknown' })
                }
                $result.regions += @{
                    regionIndex = $regionIndex; location = $location.location; platformVersion = $location.platform
                    networkMode = $mode; modeScope = 'Service-level virtualNetworkType; regional subnet reference evaluated separately'
                    subnetReferenceAvailable = -not [string]::IsNullOrWhiteSpace($subnetId); subnetReadAvailable = $null -ne $subnet
                    nsgAttachment = $(if ($null -eq $subnet) { 'Unknown' } elseif ($null -ne (Field $subnetProperties 'networkSecurityGroup')) { 'Observed' } else { 'NoAttachmentReturned' })
                    routeEvidence = @{ status = $(if ($null -ne (Field $region 'routeTable')) { 'Observed' } else { 'UnknownOrNoReferenceReturned' })
                        configuredRouteCount = $(if (Array-Field (Field (Field $region 'routeTable') 'properties') 'routes') {
                            @(Field (Field (Field $region 'routeTable') 'properties') 'routes' | Where-Object { $null -ne $_ }).Count
                        } else { $null })
                        effectiveRouting = 'NotAssessed' }
                    nsgBoundaries = $checks
                }
            }
            if ($allReferences -and $result.provisioningState -eq 'Succeeded') {
                $result.vnetCriterion.status = 'Met'; $result.vnetCriterion.reason = 'InjectionModeAndRegionalSubnetReferencesObserved'
            } elseif ($result.provisioningState -ne 'Succeeded') { $result.vnetCriterion.reason = 'DeploymentStateUnverified' }
            $result.proxyPaths = Get-Mzk9ProxyPaths -Gateways @(Field (Field (Field $Snapshot 'network') 'applicationGateways') 'items' | Where-Object { $null -ne $_ }) -Endpoints $endpoints
            $gateways = @(Field (Field (Field $Snapshot 'network') 'applicationGateways') 'items' | Where-Object { $null -ne $_ })
            foreach ($path in $result.proxyPaths) {
                $gateway = $gateways[$path.proxyIndex - 1]
                $rechecks = @(Field $Snapshot 'gatewayRechecks' | Where-Object { (Field $_ 'resourceId') -eq (Field $gateway 'id') })
                $rechecked = $rechecks.Count -eq 1 -and $null -ne (Field $rechecks[0] 'resource')
                $path.rechecked = $rechecked
                $path.configurationDriftDetected = $false
                if ($rechecked) {
                    if ((Field (Field $rechecks[0] 'resource') 'id') -ne (Field $gateway 'id')) { throw 'NETWORK_RESPONSE_SCOPE_MISMATCH' }
                    $path.configurationDriftDetected = (Get-Mzk9GatewayDigest $gateway) -ne (Get-Mzk9GatewayDigest (Field $rechecks[0] 'resource'))
                    if ($path.configurationDriftDetected) { $path.status = 'Unknown'; $path.reason = 'ProxyConfigurationDriftDetected' }
                } elseif ($path.status -eq 'Met') { $path.status = 'Unknown'; $path.reason = 'ProxyConfigurationRecheckUnavailable' }
            }
        }
        if ($drift) {
            $result.currentIsolationCriterion.status = 'Unknown'; $result.currentIsolationCriterion.reason = 'ConfigurationDriftDetected'
            $result.vnetCriterion.status = 'Unknown'; $result.vnetCriterion.reason = 'ConfigurationDriftDetected'
            foreach ($region in $result.regions) {
                foreach ($check in $region.nsgBoundaries) {
                    $check.status = 'Unknown'; $check.reason = 'ConfigurationDriftDetected'
                    $check.ruleResults = $null; $check.ruleEvidence = @(); $check.terminalPriority = $null
                }
            }
            foreach ($path in $result.proxyPaths) { $path.status = 'Unknown'; $path.reason = 'ApimConfigurationDriftDetected' }
        }
        if ($report.freshness.status -ne 'Within30Minutes' -and $result.currentIsolationCriterion.status -ne 'NotApplicable') {
            $result.currentIsolationCriterion.status = 'Unknown'; $result.currentIsolationCriterion.reason = 'SnapshotStaleOrTimeUnverified'
        }
        if ($result.regions.Count -eq 0 -and $null -ne $service) {
            $locations = @(@{ location = Field $service 'location'; properties = $p })
            $locations += @(Field $p 'additionalLocations' | Where-Object { $null -ne $_ } | ForEach-Object { @{ location = Field $_ 'location'; properties = $_ } })
            $regionIndex = 0
            foreach ($location in $locations) {
                $regionIndex++
                $result.regions += @{
                    regionIndex = $regionIndex; location = $location.location; platformVersion = Field $location.properties 'platformVersion'
                    networkMode = $(if ($mode) { $mode } else { $null }); modeScope = 'Service-level virtualNetworkType'
                    nsgBoundaries = @(); injectionChecks = $(if ($classification -eq 'Unknown' -or -not $mode) { 'Unknown' } else { 'NotApplicable' })
                }
            }
        }
        $regionalProperties = @($p) + @(Field $p 'additionalLocations' | Where-Object { $null -ne $_ })
        $ordinal = 0
        foreach ($region in $result.regions) {
            if ($ordinal -ge $regionalProperties.Count) { break }
            $properties = $regionalProperties[$ordinal]
            $ordinal++
            $region.publicVipObservation = @{
                status = $(if (Array-Field $properties 'publicIPAddresses') { 'Observed' } else { 'Unknown' })
                count = $(if (Array-Field $properties 'publicIPAddresses') { @(Field $properties 'publicIPAddresses' | Where-Object { $null -ne $_ }).Count } else { $null })
                disposition = 'None; VIP presence is not an isolation or incident verdict'
            }
            $region.privateVipObservation = @{
                status = $(if (Array-Field $properties 'privateIPAddresses') { 'Observed' } else { 'Unknown' })
                count = $(if (Array-Field $properties 'privateIPAddresses') { @(Field $properties 'privateIPAddresses' | Where-Object { $null -ne $_ }).Count } else { $null })
            }
        }
        $listing = Field $extra 'advisoryListing'
        $listingTime = Evidence-Time (Field $listing 'observedAt')
        if ($null -ne $listingTime -and $listingTime -le $Now.AddMinutes(5) -and
            (Field $listing 'trackingId') -eq 'MZK9-GH0' -and (Field $listing 'source') -eq 'CustomerServiceHealthImpactedResources') {
            if ((Field $listing 'status') -eq 'Listed') { $result.advisoryListing.status = 'Listed' }
            elseif ((Field $listing 'status') -eq 'NotListed' -and (True-Field $listing 'completeScopedView')) { $result.advisoryListing.status = 'NotListedInVerifiedScopedView' }
            $result.advisoryListing.observedAt = $listingTime.ToString('o')
            $result.advisoryListing.verification = 'Operator-supplied advisory check; not independently retrieved by this tool'
        }
        $privateObservations = @()
        foreach ($observation in @(Field $extra 'sourceObservations' | Where-Object { $null -ne $_ })) {
            $time = Evidence-Time (Field $observation 'observedAt')
            if ($null -eq $time -or $time -gt $Now.AddMinutes(5) -or
                (Field $observation 'source') -notin @('ApiManagementGatewayLogs', 'ApplicationGatewayAccessLogs', 'ApprovedProjectedProxyLogs')) { throw 'INVALID_SOURCE_OBSERVATION' }
            $candidates = Get-Mzk9IpCandidates -Network (Field $Snapshot 'network') -PeerIp ([string](Field $observation 'clientIp'))
            $result.sourceObservations += @{
                source = Field $observation 'source'; observedAt = $time.ToString('o'); candidateCount = $candidates.Count
                candidateTypes = @($candidates | ForEach-Object { $_.type } | Sort-Object -Unique)
                status = $(if ($candidates.Count -gt 0) { 'CandidateMatches' } else { 'Unknown' })
                scope = 'Reported client IP versus supplied inventory only; not authenticated ownership, historical address ownership, trusted caller status, or management-endpoint activity.'
            }
            $privateObservations += @{ clientIp = Field $observation 'clientIp'; observedAt = $time.ToString('o'); candidates = $candidates }
        }
        if ($result.sourceObservations.Count -gt 0) {
            $result.sourceTrafficEvidence.status = 'ReportedPeerAddressesOnly'
            $result.sourceTrafficEvidence.reason = 'ExistingProjectedRecordsDoNotEstablishManagementActivityOrOwnership'
        }
        $operator = @{
            index = $index; resourceId = $id; endpoints = $endpoints; sourceObservations = $privateObservations
            applicationGateways = @(Get-Mzk9TrafficGateways (Field $Snapshot 'network') $privateObservations $result.proxyPaths)
            closingConfiguration = $(if ($null -ne $closing) {
                @{ networkMode = Field (Field $closing 'properties') 'virtualNetworkType'; sku = Field (Field $closing 'sku') 'name'; endpoints = Get-Mzk9Endpoints $closing }
            } else { $null })
            regions = @(
                foreach ($deployment in $result.regions) {
                    $properties = $regionalProperties[$deployment.regionIndex - 1]
                    $subnetId = Field (Field $properties 'virtualNetworkConfiguration') 'subnetResourceId'
                    $matches = @(Field $serviceSnapshot 'regions' | Where-Object { (Field $_ 'location') -eq $deployment.location -and
                        (Field (Field $_ 'subnet') 'id') -eq $subnetId })
                    $region = if ($matches.Count -eq 1) { $matches[0] } else { $null }
                    $subnet = Field $region 'subnet'
                    $nsg = Field $region 'networkSecurityGroup'
                    @{ regionIndex = $deployment.regionIndex; location = $deployment.location; subnetId = $subnetId
                        nsgId = Field (Field (Field $subnet 'properties') 'networkSecurityGroup') 'id'
                        publicIps = $(if (Array-Field $properties 'publicIPAddresses') { ,@(Get-Mzk9IpAddresses $properties 'publicIPAddresses') })
                        privateIps = $(if (Array-Field $properties 'privateIPAddresses') { ,@(Get-Mzk9IpAddresses $properties 'privateIPAddresses') })
                        routeTableId = Field (Field $region 'routeTable') 'id'
                        subnetPrefixes = @(@(Field (Field $subnet 'properties') 'addressPrefix') + @(Field (Field $subnet 'properties') 'addressPrefixes') | Where-Object { $null -ne $_ })
                        nsgRules = @(
                            foreach ($rule in @(@(Field (Field $nsg 'properties') 'securityRules') + @(Field (Field $nsg 'properties') 'defaultSecurityRules') | Where-Object { $null -ne $_ })) {
                                $rp = Field $rule 'properties'
                                @{ name = Field $rule 'name'; priority = Field $rp 'priority'; direction = Field $rp 'direction'; access = Field $rp 'access'; protocol = Field $rp 'protocol'
                                    sourceAddresses = @(Get-Selectors $rp 'sourceAddressPrefix' 'sourceAddressPrefixes')
                                    destinationAddresses = @(Get-Selectors $rp 'destinationAddressPrefix' 'destinationAddressPrefixes')
                                    sourcePorts = @(Get-Selectors $rp 'sourcePortRange' 'sourcePortRanges')
                                    destinationPorts = @(Get-Selectors $rp 'destinationPortRange' 'destinationPortRanges') }
                            }
                        ) }
                }
            )
        }
        $namedValues = Field $entry 'namedValues'
        if ($null -ne $namedValues) {
            $operator.namedValues = @{
                complete = True-Field $namedValues 'complete'
                errorCategory = Error-Category (Field $namedValues 'errorCategory')
                items = @(
                    foreach ($item in @(Field $namedValues 'items' | Where-Object { $_ -is [System.Collections.IDictionary] })) {
                        $name = Field $item 'name'
                        if ($name -isnot [string] -or $name -notmatch '\A[A-Za-z0-9._-]{1,256}\z') { throw 'INVALID_NAMED_VALUE_METADATA' }
                        $type = Field $item 'type'
                        if ($type -notin @('Key Vault', 'Secret', 'Plain')) { $type = 'Unknown' }
                        $timestamp = if ($type -eq 'Key Vault') { Evidence-Time (Field $item 'lastAccessUtc') }
                        $status = if ($type -eq 'Key Vault') {
                            switch (Field $item 'syncStatus') {
                                'Success' { 'Success' }
                                { $_ -in @('Failure', 'Failed', 'Error') } { 'Failed' }
                                default { 'Unknown' }
                            }
                        }
                        @{ name = $name; type = $type
                            lastAccessUtc = $(if ($null -ne $timestamp) { $timestamp.ToString('o') })
                            syncStatus = $status }
                    }
                )
            }
        }
        $private.Add($operator)
        $results.Add($result)
    }
    $report.services = $results.ToArray()
    $report.networkInventory = @(
        foreach ($type in @('applicationGateways', 'networkInterfaces', 'publicIPAddresses', 'loadBalancers')) {
            $inventory = Field (Field $Snapshot 'network') $type
            @{ type = $type; complete = True-Field $inventory 'complete'; count = @(Field $inventory 'items' | Where-Object { $null -ne $_ }).Count
                status = $(if ($null -eq $inventory) { 'NotCollected' } elseif (True-Field $inventory 'complete') { 'Collected' } else { 'Unknown' })
                errorCategory = Error-Category (Field $inventory 'errorCategory'); reads = @(Read-Evidence (Field $inventory 'reads')) }
        }
    )
    $report.summary = @{
        classic = @($report.services | Where-Object skuClassification -eq 'Classic').Count
        excluded = @($report.services | Where-Object skuClassification -eq 'ExcludedByCurrentAdvisory').Count
        unknownSku = @($report.services | Where-Object skuClassification -eq 'Unknown').Count
        vnetClauseNotMet = @($report.services | Where-Object { $_.vnetCriterion.status -eq 'NotMet' }).Count
        nsgBoundaryNotMet = @($report.services | ForEach-Object { $_.regions } | ForEach-Object { $_.nsgBoundaries } | Where-Object status -eq 'NotMet').Count
        proxyBindingNotMet = @($report.services | ForEach-Object { $_.proxyPaths } | Where-Object status -eq 'NotMet').Count
        historicallyVerified = 0
    }
    return @{ report = $report; privateDetails = $private.ToArray() }
}

Export-ModuleMember -Function Invoke-Mzk9Assessment, Get-Mzk9NsgBoundary, Get-Mzk9ProxyPaths, Get-Mzk9IpCandidates,
    Get-Mzk9ServiceDigest, Get-Mzk9GatewayDigest
