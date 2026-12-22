<#
.SYNOPSIS
    Read-only compromise-indicator scan for an Azure subscription.
.DESCRIPTION
    Collects open Defender alerts, Activity Log changes, exposure, cost anomalies, Entra identity risk
    and Log Analytics hunting results. Results are indicators, not proof of compromise. Every check
    reports Collected/Failed so that a missing log source is never read as "clean".
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$SubscriptionId,
    [ValidateRange(1, 90)][int]$LookbackDays = 30,
    [string]$OutDir = './reports',
    [string]$ResumeActivityFrom,
    [ValidateRange(1, 7)][int]$ActivityWindowDays = 7,
    [ValidateRange(1, 8)][int]$LogQueryConcurrency = 3,
    [switch]$SkipIdentity,
    [switch]$SkipLogAnalytics
)

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$stem = Join-Path $OutDir "ThreatHunt_$stamp"
$until = [datetime]::UtcNow
$since = $until.AddDays(-$LookbackDays)
$activityCheckpointPath = if ($ResumeActivityFrom) { $ResumeActivityFrom } else { "${stem}_ActivityCheckpoint.json" }
if ($ResumeActivityFrom) {
    if (-not (Test-Path -LiteralPath $ResumeActivityFrom -PathType Leaf)) { throw "Activity checkpoint not found: $ResumeActivityFrom" }
    $prior = Get-Content -LiteralPath $ResumeActivityFrom -Raw | ConvertFrom-Json -ErrorAction Stop
    $priorWindowDays = if ($prior.windowDays) { $prior.windowDays } else { 7 }
    if ($prior.version -ne 1 -or $prior.subscriptionId -ne "$SubscriptionId" -or $prior.lookbackDays -ne $LookbackDays -or
        $priorWindowDays -ne $ActivityWindowDays -or -not $prior.startUtc -or -not $prior.endUtc -or $prior.windows -isnot [array]) {
        throw 'Activity checkpoint does not match this subscription, lookback, window size or checkpoint format.'
    }
    $since = [datetime]::Parse($prior.startUtc).ToUniversalTime()
    $until = [datetime]::Parse($prior.endUtc).ToUniversalTime()
}
$sinceText = $since.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$untilText = $until.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$arm = 'https://management.azure.com'
$findings = [System.Collections.Generic.List[object]]::new()
$checks = [System.Collections.Generic.List[object]]::new()
$tokens = @{}
$requestStats = @{ requests = 0; retries = 0 }

function Get-HuntToken([string]$Audience) {
    $token = $tokens[$Audience]
    if (-not $token -or $token.Expires -le [datetime]::UtcNow.AddMinutes(2)) {
        $raw = az account get-access-token --subscription "$SubscriptionId" --resource "$Audience" -o json
        if ($LASTEXITCODE -ne 0) { throw "Azure CLI could not obtain a token for $Audience (exit $LASTEXITCODE)." }
        $response = ($raw -join "`n") | ConvertFrom-Json
        if (-not $response.accessToken -or -not $response.expires_on) { throw "Azure CLI returned incomplete token metadata for $Audience." }
        $token = @{ Value = $response.accessToken; Expires = [DateTimeOffset]::FromUnixTimeSeconds($response.expires_on).UtcDateTime }
        $tokens[$Audience] = $token
    }
    return $token.Value
}

function Invoke-AzRest {
    param([string]$Url, [string]$Method = 'get', $Body, [string]$Resource)
    $uri = [uri]$Url
    if ($uri.Scheme -ne 'https' -or -not $uri.IsDefaultPort -or $uri.UserInfo -or
        $uri.Host -notin 'management.azure.com','graph.microsoft.com','api.loganalytics.io') { throw 'Unexpected Azure API URL.' }
    $audience = if ($Resource) { $Resource } else { $arm }
    $token = Get-HuntToken $audience
    $request = @{ Uri = $uri; Method = $Method; Headers = @{ Authorization = "Bearer $token" }; TimeoutSec = 60; MaximumRedirection = 0 }
    if ($null -ne $Body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10))
    }
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        try {
            $requestStats.requests++
            return Invoke-RestMethod @request
        } catch {
            if (-not $_.Exception.Response) { throw }
            $status = [int]$_.Exception.Response.StatusCode
            if ($status -in 429,503 -and $attempt -lt 3) {
                $retryAfter = 0
                $header = $_.Exception.Response.Headers['Retry-After']
                if (-not [int]::TryParse([string]$header, [ref]$retryAfter)) {
                    $retryDate = [datetimeoffset]::MinValue
                    if ([datetimeoffset]::TryParse([string]$header, [ref]$retryDate)) {
                        $retryAfter = [math]::Max(0, [math]::Ceiling(($retryDate - [datetimeoffset]::UtcNow).TotalSeconds))
                    } else { $retryAfter = [math]::Pow(2, $attempt + 1) }
                }
                if ($retryAfter -gt 120) { throw "Azure API $($uri.Host) requested retry after $retryAfter seconds; retry this check later." }
                $requestStats.retries++
                Start-Sleep -Seconds $retryAfter
                continue
            }
            $code = if ($_.ErrorDetails.Message) {
                try { ($_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction Stop).error.code } catch { 'Error response was not JSON' }
            }
            throw "Azure API $($uri.Host) returned HTTP $status ($code)."
        }
    }
}

function Get-AzPaged {
    param([string]$Url, [string]$Resource, [int]$MaxPages = 100)
    $all = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $hostName = ([uri]$Url).Host
    $page = 0
    while ($Url) {
        if ($seen.ContainsKey($Url) -or $page -ge $MaxPages) { throw "Pagination did not complete after $page page(s)." }
        if (([uri]$Url).Host -ne $hostName) { throw 'Unexpected pagination host.' }
        $seen[$Url] = $true
        $page++
        $response = Invoke-AzRest -Url $Url -Resource $Resource
        if ($response.value -isnot [array]) { throw 'Azure API response has no value array.' }
        foreach ($item in @($response.value)) { $all.Add($item) }
        if ($page % 50 -eq 0) { Write-Host "  $hostName`: $page pages, $($all.Count) records so far" }
        $Url = if ($response.nextLink) { [string]$response.nextLink } elseif ($response.'@odata.nextLink') { [string]$response.'@odata.nextLink' } else { $null }
    }
    return $all.ToArray()
}

function Add-Check($Name, $Status, $Count, $Detail) {
    $checks.Add([pscustomobject]@{ Check = $Name; Status = $Status; Records = $Count; Detail = $Detail })
}

function Add-Finding($Severity, $Category, $Title, $Resource, $Time, $Detail, $Evidence) {
    $findings.Add([pscustomobject]@{
        Severity = $Severity; Category = $Category; Title = $Title; Resource = $Resource
        TimeUtc = $Time; Detail = $Detail; Evidence = $Evidence
    })
}

function Invoke-Check($Name, [scriptblock]$Body) {
    Write-Host "Checking $Name..."
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $before = $requestStats.requests
    try { & $Body } catch { Add-Check $Name 'Failed' 0 ($_.Exception.Message -replace '\s+', ' ') }
    finally {
        $timer.Stop()
        Write-Host ("  {0}: {1:N1}s; {2} request(s)" -f $Name, $timer.Elapsed.TotalSeconds, ($requestStats.requests - $before))
        $timings.Add([pscustomobject]@{ Check = $Name; Seconds = [math]::Round($timer.Elapsed.TotalSeconds, 2); Requests = $requestStats.requests - $before })
    }
}

$timings = [System.Collections.Generic.List[object]]::new()
function Get-ResourceName($Id) { if ($Id) { ($Id -split '/')[-1] } }

# 1. Open Defender alerts
Invoke-Check 'Defender alerts' {
    $alerts = @(Get-AzPaged "$arm/subscriptions/$SubscriptionId/providers/Microsoft.Security/alerts?api-version=2022-01-01")
    $recentOpen = @($alerts | Where-Object {
        $p = $_.properties
        if ($p.status -in 'Active','New','InProgress') {
            $t = if ($p.timeGeneratedUtc) { $p.timeGeneratedUtc } else { $p.startTimeUtc }
            $t -and ([datetime]$t).ToUniversalTime() -ge $since
        }
    })
    foreach ($a in $recentOpen) {
        $p = $a.properties
        $sev = switch ($p.severity) { 'High' { 'High' } 'Medium' { 'Medium' } default { 'Low' } }
        $ids = @($p.resourceIdentifiers | ForEach-Object { $_.azureResourceId } | Where-Object { $_ }) -join '; '
        Add-Finding $sev 'Defender alert' "$($p.alertDisplayName) [$($p.status)]" $ids $p.timeGeneratedUtc $p.description ($p.intent)
    }
    ConvertTo-Json -InputObject $recentOpen -Depth 100 | Set-Content -LiteralPath "${stem}_DefenderAlerts.json" -Encoding utf8
    Add-Check 'Defender alerts' 'Collected' $recentOpen.Count "Only Active, New or InProgress alerts in the $LookbackDays-day lookback."
}

# 2. Activity Log changes commonly used by attackers
$riskyOperations = [ordered]@{
    'microsoft.authorization/roleassignments/write'       = @('High', 'Role assignment created/changed')
    'microsoft.authorization/roledefinitions/write'       = @('High', 'Custom role created/changed')
    'microsoft.authorization/elevateaccess/action'        = @('High', 'Tenant-wide access elevation')
    'microsoft.insights/diagnosticsettings/delete'        = @('High', 'Diagnostic setting deleted (log tampering)')
    'microsoft.security/pricings/write'                   = @('High', 'Defender plan changed')
    'microsoft.security/securitycontacts/delete'          = @('Medium', 'Security contact deleted')
    'microsoft.authorization/locks/delete'                = @('Medium', 'Resource lock deleted')
    'microsoft.authorization/policyassignments/delete'    = @('High', 'Policy assignment deleted')
    'microsoft.authorization/policyexemptions/write'      = @('Medium', 'Policy exemption created')
    'microsoft.network/networksecuritygroups/securityrules/write' = @('Medium', 'NSG rule created/changed')
    'microsoft.network/networksecuritygroups/securityrules/delete' = @('Medium', 'NSG rule deleted')
    'microsoft.network/azurefirewalls/delete'             = @('High', 'Azure Firewall deleted')
    'microsoft.network/frontdoorwebapplicationfirewallpolicies/write' = @('Medium', 'WAF policy changed')
    'microsoft.network/frontdoorwebapplicationfirewallpolicies/delete' = @('High', 'WAF policy deleted')
    'microsoft.cdn/profiles/securitypolicies/write'       = @('Medium', 'Front Door security policy changed')
    'microsoft.storage/storageaccounts/listkeys/action'   = @('Medium', 'Storage account keys listed')
    'microsoft.storage/storageaccounts/regeneratekey/action' = @('Medium', 'Storage account key regenerated')
    'microsoft.web/sites/config/list/action'              = @('Medium', 'App settings/secrets listed')
    'microsoft.web/sites/publishxml/action'               = @('Medium', 'Publish profile downloaded')
    'microsoft.web/sites/config/write'                    = @('Low', 'App configuration changed')
    'microsoft.sql/servers/firewallrules/write'           = @('Medium', 'SQL firewall rule created/changed')
    'microsoft.sql/servers/auditingsettings/write'        = @('Medium', 'SQL auditing changed')
    'microsoft.sql/servers/administrators/write'          = @('High', 'SQL admin changed')
    'microsoft.keyvault/vaults/write'                     = @('Medium', 'Key Vault settings changed')
    'microsoft.keyvault/vaults/accesspolicies/write'      = @('High', 'Key Vault access policy changed')
    'microsoft.compute/virtualmachines/runcommand/action' = @('High', 'VM run command executed')
    'microsoft.compute/virtualmachines/extensions/write'  = @('Medium', 'VM extension installed/changed')
    'microsoft.compute/virtualmachines/write'             = @('Low', 'VM created/changed')
    'microsoft.compute/virtualmachinescalesets/write'     = @('Medium', 'VM scale set created/changed')
    'microsoft.automation/automationaccounts/runbooks/write' = @('Medium', 'Automation runbook created/changed')
    'microsoft.containerinstance/containergroups/write'   = @('Medium', 'Container group created/changed')
    'microsoft.containerservice/managedclusters/write'    = @('Low', 'AKS cluster created/changed')
}
Invoke-Check 'Activity Log' {
    $completed = @{}
    if ($prior) {
        foreach ($window in $prior.windows) {
            if (-not $window.provider -or -not $window.startUtc -or -not $window.endUtc -or $window.matches -isnot [array]) {
                throw 'Malformed Activity Log checkpoint window.'
            }
            $completed["$($window.provider)|$($window.startUtc)|$($window.endUtc)"] = $window
        }
    } else {
        @{
            version = 1; subscriptionId = "$SubscriptionId"; lookbackDays = $LookbackDays; windowDays = $ActivityWindowDays
            startUtc = $since.ToString('o'); endUtc = $until.ToString('o'); windows = @()
        } | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $activityCheckpointPath -Encoding utf8 -ErrorAction Stop
    }
    $providers = @($riskyOperations.Keys | ForEach-Object { ($_ -split '/')[0] } | Sort-Object -Unique)
    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($provider in $providers) {
        for ($start = $since; $start -lt $until; $start = $end) {
            $end = if ($start.AddDays($ActivityWindowDays) -lt $until) { $start.AddDays($ActivityWindowDays) } else { $until }
            $startText = $start.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            $endText = $end.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            $windowKey = "$provider|$startText|$endText"
            if ($completed.ContainsKey($windowKey)) { continue }
            $filter = [uri]::EscapeDataString("eventTimestamp ge '$startText' and eventTimestamp le '$endText' and resourceProvider eq '$provider'")
            $url = "$arm/subscriptions/$SubscriptionId/providers/Microsoft.Insights/eventtypes/management/values?api-version=2015-04-01&`$filter=$filter"
            $seenPages = @{}
            $matches = [System.Collections.Generic.List[object]]::new()
            $count = 0
            try {
                while ($url) {
                    if ($seenPages.ContainsKey($url) -or $seenPages.Count -ge 500) { throw "Pagination did not complete after $($seenPages.Count) page(s)." }
                    $uri = [uri]$url
                    if ($uri.Scheme -ne 'https' -or $uri.Host -ne 'management.azure.com') { throw 'Unexpected Activity Log pagination URL.' }
                    $seenPages[$url] = $true
                    $page = Invoke-AzRest -Url $url
                    if ($page.value -isnot [array]) { throw 'Activity Log response has no value array.' }
                    foreach ($event in $page.value) {
                        $count++
                        $operation = ([string]$event.operationName.value).ToLowerInvariant()
                        if ($riskyOperations.Contains($operation) -and $event.status.value -in 'Succeeded','Accepted') {
                            $matches.Add([pscustomobject]@{
                                EventId = $event.eventDataId; Operation = $operation; Status = $event.status.value
                                Resource = $event.resourceId; TimeUtc = $event.eventTimestamp; Caller = $event.caller
                                ClientIp = $event.httpRequest.clientIpAddress; CorrelationId = $event.correlationId
                            })
                        }
                    }
                    $url = $page.nextLink
                }
                $completed[$windowKey] = [pscustomobject]@{
                    provider = $provider; startUtc = $startText; endUtc = $endText
                    eventsScanned = $count; matches = $matches.ToArray()
                }
                $checkpoint = @{
                    version = 1; subscriptionId = "$SubscriptionId"; lookbackDays = $LookbackDays; windowDays = $ActivityWindowDays
                    startUtc = $since.ToString('o'); endUtc = $until.ToString('o'); windows = @($completed.Values)
                }
                $tempCheckpoint = "${activityCheckpointPath}.$([guid]::NewGuid().ToString('N')).tmp"
                try {
                    ConvertTo-Json -InputObject $checkpoint -Depth 12 | Set-Content -LiteralPath $tempCheckpoint -Encoding utf8 -ErrorAction Stop
                    Move-Item -LiteralPath $tempCheckpoint -Destination $activityCheckpointPath -Force -ErrorAction Stop
                } finally {
                    if (Test-Path -LiteralPath $tempCheckpoint) { Remove-Item -LiteralPath $tempCheckpoint -Force }
                }
            } catch {
                $completed.Remove($windowKey)
                $failed.Add("${provider} ${startText}: $($_.Exception.Message)")
                Write-Warning "Activity Log window incomplete: $($failed[$failed.Count - 1])"
            }
        }
    }
    $seenEvents = @{}
    $count = 0
    foreach ($window in $completed.Values) {
        $count += $window.eventsScanned
        foreach ($event in $window.matches) {
            $eventKey = if ($event.EventId) { $event.EventId } else { "$($event.CorrelationId)|$($event.Operation)|$($event.TimeUtc)|$($event.Resource)|$($event.Status)" }
            if ($seenEvents.ContainsKey($eventKey)) { continue }
            $seenEvents[$eventKey] = $true
            $rule = $riskyOperations[$event.Operation]
            if (-not $rule) { throw 'Activity checkpoint contains an unknown operation.' }
            Add-Finding $rule[0] 'Activity Log' $rule[1] $event.Resource $event.TimeUtc "Caller: $($event.Caller); IP: $($event.ClientIp); Operation: $($event.Operation)" $event.CorrelationId
        }
    }
    $status = if ($failed.Count -and $completed.Count) { 'Partial' } elseif ($failed.Count) { 'Failed' } else { 'Collected' }
    $detail = "$count events scanned in $($completed.Count) completed provider/$ActivityWindowDays-day windows; provider-scoped search may miss events classified under another provider. Checkpoint: $activityCheckpointPath."
    if ($failed.Count) { $detail += " $($failed.Count) windows failed: $($failed -join '; ')" }
    Add-Check 'Activity Log' $status $seenEvents.Count $detail
}

# 3. Daily cost spikes by service (crypto-mining and abuse indicator)
Invoke-Check 'Cost anomaly' {
    $body = @{
        type = 'ActualCost'; timeframe = 'Custom'
        timePeriod = @{ from = $since.ToString('yyyy-MM-dd'); to = [datetime]::UtcNow.ToString('yyyy-MM-dd') }
        dataset = @{
            granularity = 'Daily'
            aggregation = @{ totalCost = @{ name = 'Cost'; function = 'Sum' } }
            grouping = @(@{ type = 'Dimension'; name = 'ServiceName' })
        }
    }
    $result = Invoke-AzRest -Method post -Url "$arm/subscriptions/$SubscriptionId/providers/Microsoft.CostManagement/query?api-version=2023-03-01" -Body $body
    if ($result.properties.nextLink) { throw 'Cost Management returned additional pages; the cost anomaly check is incomplete.' }
    $columns = @($result.properties.columns | ForEach-Object { $_.name })
    $costIndex = [array]::IndexOf($columns, 'Cost'); if ($costIndex -lt 0) { $costIndex = [array]::IndexOf($columns, 'PreTaxCost') }
    $dateIndex = [array]::IndexOf($columns, 'UsageDate')
    $serviceIndex = [array]::IndexOf($columns, 'ServiceName')
    if ($costIndex -lt 0 -or $dateIndex -lt 0 -or $serviceIndex -lt 0) { throw 'Unexpected cost query columns' }
    $rows = @($result.properties.rows)
    foreach ($group in ($rows | Group-Object { $_[$serviceIndex] })) {
        $costs = @($group.Group | ForEach-Object { [double]$_[$costIndex] } | Sort-Object)
        if ($costs.Count -lt 7) { continue }
        $median = $costs[[int][math]::Floor($costs.Count / 2)]
        foreach ($row in $group.Group) {
            $cost = [double]$row[$costIndex]
            if ($cost -ge 50 -and $cost -ge ([math]::Max($median, 1) * 3)) {
                Add-Finding 'Medium' 'Cost anomaly' "Daily spend spike: $($group.Name)" $group.Name $row[$dateIndex] ("Cost {0:N2} vs median {1:N2}" -f $cost, $median) ''
            }
        }
    }
    Add-Check 'Cost anomaly' 'Collected' $rows.Count 'Daily cost by service compared to each service median (spike = at least 3x median and 50 or more)'
}

# 4. Exposure that an attacker could use today
$riskyPorts = '22', '23', '445', '1433', '3306', '3389', '5432', '5985', '5986', '*'
Invoke-Check 'Storage exposure' {
    $accounts = @(Get-AzPaged "$arm/subscriptions/$SubscriptionId/providers/Microsoft.Storage/storageAccounts?api-version=2023-05-01")
    foreach ($s in $accounts) {
        $p = $s.properties
        if ($p.allowBlobPublicAccess -eq $true) { Add-Finding 'Medium' 'Exposure' 'Storage allows anonymous blob access' $s.id '' 'allowBlobPublicAccess=true' '' }
        if ($p.networkAcls.defaultAction -eq 'Allow' -and $p.publicNetworkAccess -ne 'Disabled') { Add-Finding 'Low' 'Exposure' 'Storage reachable from all networks' $s.id '' 'networkAcls.defaultAction=Allow' '' }
    }
    Add-Check 'Storage exposure' 'Collected' $accounts.Count 'Storage accounts evaluated'
}
Invoke-Check 'NSG exposure' {
    $nsgs = @(Get-AzPaged "$arm/subscriptions/$SubscriptionId/providers/Microsoft.Network/networkSecurityGroups?api-version=2023-09-01")
    foreach ($n in $nsgs) {
        foreach ($r in @($n.properties.securityRules)) {
            $rp = $r.properties
            $sources = @($rp.sourceAddressPrefix) + @($rp.sourceAddressPrefixes)
            if ($rp.direction -ne 'Inbound' -or $rp.access -ne 'Allow' -or -not ($sources | Where-Object { $_ -in '*', '0.0.0.0/0', 'Internet' })) { continue }
            $ports = @($rp.destinationPortRange) + @($rp.destinationPortRanges) | Where-Object { $_ }
            $exposed = @($ports | Where-Object { $_ -in $riskyPorts })
            if ($exposed) { Add-Finding 'High' 'Exposure' 'NSG allows internet to management/database port' $n.id '' "Rule $($r.name), ports: $($exposed -join ',')" '' }
        }
    }
    Add-Check 'NSG exposure' 'Collected' $nsgs.Count 'NSGs evaluated'
}
Invoke-Check 'SQL firewall exposure' {
    $servers = @(Get-AzPaged "$arm/subscriptions/$SubscriptionId/providers/Microsoft.Sql/servers?api-version=2021-11-01")
    foreach ($s in $servers) {
        $rules = @(Get-AzPaged "$arm$($s.id)/firewallRules?api-version=2021-11-01")
        foreach ($r in $rules) {
            if ($r.properties.startIpAddress -eq '0.0.0.0' -and $r.properties.endIpAddress -eq '255.255.255.255') {
                Add-Finding 'High' 'Exposure' 'SQL firewall open to entire internet' $s.id '' "Rule $($r.name)" ''
            } elseif ($r.properties.startIpAddress -eq '0.0.0.0' -and $r.properties.endIpAddress -eq '0.0.0.0') {
                Add-Finding 'Low' 'Exposure' 'SQL allows all Azure services' $s.id '' "Rule $($r.name)" ''
            }
        }
    }
    Add-Check 'SQL firewall exposure' 'Collected' $servers.Count 'SQL logical servers evaluated'
}

# 5. Entra identity signals (needs Graph permissions; failure is reported, not hidden)
if ($SkipIdentity) { Add-Check 'Entra identity risk' 'Skipped' 0 'Not requested' } else {
    $graph = 'https://graph.microsoft.com'
    Invoke-Check 'Entra risky users' {
        $filter = [uri]::EscapeDataString("riskState eq 'atRisk' or riskState eq 'confirmedCompromised'")
        $users = @(Get-AzPaged "$graph/v1.0/identityProtection/riskyUsers?`$filter=$filter" -Resource $graph)
        foreach ($u in $users) { Add-Finding 'High' 'Identity' "Risky user: $($u.riskLevel) / $($u.riskState)" $u.userPrincipalName $u.riskLastUpdatedDateTime 'Entra ID Protection' '' }
        Add-Check 'Entra risky users' 'Collected' $users.Count 'Users at risk or confirmed compromised'
    }
    Invoke-Check 'Entra risk detections' {
        $detections = @(Get-AzPaged "$graph/v1.0/identityProtection/riskDetections?`$filter=detectedDateTime ge $sinceText" -Resource $graph -MaxPages 20)
        foreach ($d in $detections) { Add-Finding 'Medium' 'Identity' "Risk detection: $($d.riskEventType)" $d.userPrincipalName $d.detectedDateTime "IP $($d.ipAddress); $($d.riskState)" '' }
        Add-Check 'Entra risk detections' 'Collected' $detections.Count 'Risk detections in lookback window'
    }
    Invoke-Check 'Entra credential audit' {
        $audits = @(Get-AzPaged "$graph/v1.0/auditLogs/directoryAudits?`$filter=activityDateTime ge $sinceText" -Resource $graph -MaxPages 50)
        $names = 'Add service principal credentials', 'Add member to role', 'Add eligible member to role', 'Consent to application', 'Add owner to application', 'Update conditional access policy', 'Delete conditional access policy', 'Add application', 'Add service principal'
        $matched = @($audits | Where-Object { $_.activityDisplayName -in $names -or $_.activityDisplayName -like 'Update application*Certificates*' })
        foreach ($a in $matched) {
            $actor = if ($a.initiatedBy.user) { $a.initiatedBy.user.userPrincipalName } else { $a.initiatedBy.app.displayName }
            $target = @($a.targetResources | ForEach-Object { $_.displayName }) -join ', '
            Add-Finding 'Medium' 'Identity' $a.activityDisplayName $target $a.activityDateTime "By $actor; result $($a.result)" ''
        }
        Add-Check 'Entra credential audit' 'Collected' $matched.Count "$($audits.Count) directory audit events scanned"
    }
}

# 6. Log Analytics hunting queries
$kql = [ordered]@{
    'Sign-in failure bursts by IP' = 'SigninLogs | where ResultType !in ("0","50125","50140") | summarize Failures=count(), Users=dcount(UserPrincipalName) by IPAddress | where Failures > 50 | top 50 by Failures desc'
    'Successful sign-in after many failures' = 'let bad = SigninLogs | where ResultType !in ("0","50125","50140") | summarize Fails=count() by IPAddress | where Fails > 20; SigninLogs | where ResultType == "0" | join kind=inner bad on IPAddress | summarize Successes=count(), Fails=max(Fails) by IPAddress, UserPrincipalName | top 50 by Fails desc'
    'Key Vault secret/key reads by caller IP' = 'AzureDiagnostics | where ResourceType == "VAULTS" and OperationName in ("SecretGet","SecretList","KeyGet","KeyList","SecretBackup") | summarize Reads=count() by CallerIPAddress, OperationName, Resource | top 50 by Reads desc'
    'Front Door WAF blocks' = 'AzureDiagnostics | where Category in ("FrontDoorWebApplicationFirewallLog","FrontdoorWebApplicationFirewallLog") and action_s in ("Block","Log") | summarize Hits=count() by clientIP_s, ruleName_s, action_s | top 50 by Hits desc'
    'Anonymous blob access' = 'StorageBlobLogs | where AuthenticationType == "Anonymous" | summarize Requests=count() by CallerIpAddress, AccountName | top 50 by Requests desc'
    'SQL injection patterns in app requests' = 'AppServiceHTTPLogs | where CsUriQuery matches regex @"(?i)(union(\s|%20|\+)+select|or(\s|%20|\+)+1=1|xp_cmdshell|sleep\(|information_schema)" | summarize Requests=count() by CIp, CsHost, ScStatus | top 50 by Requests desc'
    'SQL audit failed logins' = 'AzureDiagnostics | where Category == "SQLSecurityAuditEvents" and action_name_s == "DATABASE AUTHENTICATION FAILED" | summarize Failures=count() by client_ip_s, LogicalServerName_s | top 50 by Failures desc'
}
if ($SkipLogAnalytics) { Add-Check 'Log Analytics' 'Skipped' 0 'Not requested' } else {
    Invoke-Check 'Log Analytics' {
        $workspaces = @(Get-AzPaged "$arm/subscriptions/$SubscriptionId/providers/Microsoft.OperationalInsights/workspaces?api-version=2022-10-01")
        if (-not $workspaces) {
            Add-Finding 'High' 'Visibility' 'No Log Analytics workspace found' "/subscriptions/$SubscriptionId" '' 'Historical sign-in, WAF, Key Vault and storage logs cannot be hunted. Treat missing logs as a visibility gap.' ''
            Add-Check 'Log Analytics' 'Unavailable' 0 'No workspaces in subscription; externally hosted workspaces were not queried'
            return
        }
        $queryResults = [System.Collections.Generic.List[object]]::new()
        $failures = 0
        $unavailable = 0
        $schemas = @{}
        $requirements = @{
            'Front Door WAF blocks' = @('Category','action_s','clientIP_s','ruleName_s')
            'SQL audit failed logins' = @('Category','action_name_s','client_ip_s','LogicalServerName_s')
        }
        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $client = [Net.Http.HttpClient]::new($handler)
        $client.Timeout = [timespan]::FromSeconds(60)
        try {
          foreach ($phase in @('schema','hunt')) {
            $pending = [System.Collections.Generic.List[object]]::new()
            foreach ($w in $workspaces) {
                if ($phase -eq 'schema') {
                    $pending.Add([pscustomobject]@{
                        Workspace = $w.name; WorkspaceId = $w.properties.customerId; Name = 'AzureDiagnostics'
                        Query = 'AzureDiagnostics | getschema | where ColumnName in~ ("Category", "action_s", "clientIP_s", "ruleName_s", "action_name_s", "client_ip_s", "LogicalServerName_s") | project ColumnName'
                    })
                    continue
                }
                foreach ($name in $kql.Keys) {
                    $key = [string]$w.properties.customerId
                    if ($key -and $schemas.ContainsKey($key) -and $requirements.ContainsKey($name)) {
                        $missing = @($requirements[$name] | Where-Object { $_ -notin $schemas[$key] })
                        if ($missing.Count) {
                            $unavailable++
                            Add-Check "KQL: $name ($($w.name))" 'Unavailable' 0 "Workspace schema lacks columns: $($missing -join ', ')."
                            continue
                        }
                    }
                    $pending.Add([pscustomobject]@{
                        Workspace = $w.name; WorkspaceId = $w.properties.customerId
                        Name = $name; Query = $kql[$name]
                    })
                }
            }
            for ($offset = 0; $offset -lt $pending.Count; $offset += $LogQueryConcurrency) {
                $token = Get-HuntToken 'https://api.loganalytics.io'
                $batch = [System.Collections.Generic.List[object]]::new()
                $last = [math]::Min($offset + $LogQueryConcurrency, $pending.Count)
                for ($i = $offset; $i -lt $last; $i++) {
                    $item = $pending[$i]
                    $workspaceId = [guid]::Empty
                    if (-not [guid]::TryParse([string]$item.WorkspaceId, [ref]$workspaceId)) {
                        if ($phase -eq 'schema') {
                            Add-Check "Schema: $($item.Name) ($($item.Workspace))" 'Failed' 0 'Workspace has no valid customer ID.'
                        } else {
                            $failures++
                            Add-Check "KQL: $($item.Name) ($($item.Workspace))" 'Failed' 0 'Workspace has no valid customer ID.'
                        }
                        continue
                    }
                    $url = "https://api.loganalytics.io/v1/workspaces/$workspaceId/query"
                    $body = @{ query = $item.Query; timespan = "$sinceText/$untilText" }
                    $message = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $url)
                    $message.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
                    $message.Content = [Net.Http.StringContent]::new((ConvertTo-Json -InputObject $body -Depth 10), [Text.Encoding]::UTF8, 'application/json')
                    $requestStats.requests++
                    $batch.Add([pscustomobject]@{ Item = $item; Url = $url; Body = $body; Message = $message; Task = $client.SendAsync($message) })
                }
                foreach ($entry in $batch) {
                    $item = $entry.Item
                    $response = $null
                    try {
                        $response = $entry.Task.GetAwaiter().GetResult()
                        if ([int]$response.StatusCode -in 429,503) {
                            $retryAfter = $response.Headers.RetryAfter
                            $wait = if ($retryAfter.Delta) { [math]::Ceiling($retryAfter.Delta.TotalSeconds) }
                                elseif ($retryAfter.Date) { [math]::Max(0, [math]::Ceiling(($retryAfter.Date - [datetimeoffset]::UtcNow).TotalSeconds)) }
                                else { 2 }
                            if ($wait -gt 120) { throw "Log Analytics requested retry after $wait seconds; retry this query later." }
                            $requestStats.retries++
                            Start-Sleep -Seconds $wait
                            $r = Invoke-AzRest -Method post -Url $entry.Url -Body $entry.Body -Resource 'https://api.loganalytics.io'
                        } else {
                            if (-not $response.IsSuccessStatusCode) { throw "Log Analytics returned HTTP $([int]$response.StatusCode)." }
                            $json = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                            $r = $json | ConvertFrom-Json -ErrorAction Stop
                        }
                        if ($r.error) { throw "Log Analytics returned partial results: $($r.error.message)" }
                        $table = $r.tables | Where-Object name -eq 'PrimaryResult' | Select-Object -First 1
                        if (-not $table -or $table.rows -isnot [array] -or -not $table.columns) {
                            throw 'Log Analytics returned no primary result table.'
                        }
                        $cols = @($table.columns | ForEach-Object { $_.name })
                        if ($phase -eq 'schema') {
                            $index = [array]::IndexOf($cols, 'ColumnName')
                            if ($index -lt 0) { throw 'Schema response is missing ColumnName.' }
                            $schemas[[string]$item.WorkspaceId] = @($table.rows | ForEach-Object { $_[$index] })
                            Add-Check "Schema: $($item.Name) ($($item.Workspace))" 'Collected' $table.rows.Count 'Schema checked; missing columns are reported as unavailable.'
                            continue
                        }
                        foreach ($row in @($table.rows)) {
                            $record = [ordered]@{ Workspace = $item.Workspace; Query = $item.Name }
                            for ($i = 0; $i -lt $cols.Count; $i++) { $record[$cols[$i]] = $row[$i] }
                            $queryResults.Add([pscustomobject]$record)
                            Add-Finding 'Medium' 'Log hunt' $item.Name $item.Workspace '' (($cols | ForEach-Object { $c = $_; "$c=$($record[$c])" }) -join '; ') ''
                        }
                        Add-Check "KQL: $($item.Name) ($($item.Workspace))" 'Collected' $table.rows.Count 'Query completed; results limited to top 50. Zero matches do not establish that the workspace received all relevant logs.'
                    } catch {
                        $message = (($_.Exception.Message -replace '\s+', ' ') -replace '^(.{300}).*$', '$1')
                        if ($phase -eq 'schema') {
                            Add-Check "Schema: $($item.Name) ($($item.Workspace))" 'Failed' 0 "$message Queries will be attempted without schema preflight."
                        } else {
                            $failures++
                            Add-Check "KQL: $($item.Name) ($($item.Workspace))" 'Failed' 0 $message
                        }
                    } finally {
                        if ($response) { $response.Dispose() }
                        $entry.Message.Dispose()
                    }
                }
            }
          }
        } finally {
            $client.Dispose()
        }
        ConvertTo-Json -InputObject $queryResults.ToArray() -Depth 5 | Set-Content -LiteralPath "${stem}_LogHunting.json" -Encoding utf8
        $status = if (($failures + $unavailable) -eq $workspaces.Count * $kql.Count) { 'Failed' } elseif ($failures -or $unavailable) { 'Partial' } else { 'Collected' }
        Add-Check 'Log Analytics' $status $queryResults.Count "$($workspaces.Count) workspace(s); $failures query failure(s); $unavailable unavailable due to workspace schema"
    }
}

# Outputs
function Protect-Csv($Value) { $s = [string]$Value; if ($s -match '^[=+\-@\t\r]') { "'" + $s } else { $s } }
$order = @{ High = 0; Medium = 1; Low = 2 }
$sorted = @($findings | Sort-Object { $order[$_.Severity] }, Category, TimeUtc)
$sorted | ForEach-Object { [pscustomobject]@{
    Severity = $_.Severity; Category = $_.Category; Title = Protect-Csv $_.Title; Resource = Protect-Csv $_.Resource
    TimeUtc = $_.TimeUtc; Detail = Protect-Csv $_.Detail; Evidence = Protect-Csv $_.Evidence } } |
    Export-Csv -LiteralPath "${stem}_Indicators.csv" -NoTypeInformation -Encoding utf8

$md = [System.Text.StringBuilder]::new()
[void]$md.AppendLine("# Threat Hunt - Compromise Indicator Scan")
[void]$md.AppendLine("")
[void]$md.AppendLine("Subscription: ``$SubscriptionId``  ")
[void]$md.AppendLine("Window: last $LookbackDays days (since $sinceText); generated $([datetime]::UtcNow.ToString('u'))")
[void]$md.AppendLine("")
[void]$md.AppendLine("> Indicators only. They are not proof of compromise or of its absence. Failed, Partial, Unavailable or Skipped checks are coverage gaps. Exposure is a configuration check, not an attack indicator. Entra checks are tenant-wide and workspace queries reflect each workspace's ingested data.")
[void]$md.AppendLine("")
[void]$md.AppendLine("## Coverage")
[void]$md.AppendLine("")
[void]$md.AppendLine("| Check | Status | Records | Detail |")
[void]$md.AppendLine("|---|---|---|---|")
foreach ($c in $checks) { [void]$md.AppendLine("| $($c.Check) | $($c.Status) | $($c.Records) | $(($c.Detail -replace '\|', '/')) |") }
[void]$md.AppendLine("")
[void]$md.AppendLine("## Collection timing")
[void]$md.AppendLine("")
[void]$md.AppendLine("| Check | Seconds | Requests |")
[void]$md.AppendLine("|---|---:|---:|")
foreach ($t in $timings) { [void]$md.AppendLine("| $($t.Check) | $($t.Seconds) | $($t.Requests) |") }
[void]$md.AppendLine("")
[void]$md.AppendLine("HTTP retries: $($requestStats.retries). Activity checkpoints contain sensitive data and must be access-controlled.")
[void]$md.AppendLine("")
[void]$md.AppendLine("## Summary")
[void]$md.AppendLine("")
[void]$md.AppendLine("| Category | High | Medium | Low |")
[void]$md.AppendLine("|---|---|---|---|")
foreach ($g in ($sorted | Group-Object Category | Sort-Object Name)) {
    $h = @($g.Group | Where-Object Severity -eq 'High').Count; $m = @($g.Group | Where-Object Severity -eq 'Medium').Count; $l = @($g.Group | Where-Object Severity -eq 'Low').Count
    [void]$md.AppendLine("| $($g.Name) | $h | $m | $l |")
}
foreach ($category in ($sorted | Group-Object Category | Sort-Object Name)) {
    [void]$md.AppendLine("")
    [void]$md.AppendLine("## $($category.Name)")
    [void]$md.AppendLine("")
    [void]$md.AppendLine("| Severity | Time (UTC) | Indicator | Resource | Detail |")
    [void]$md.AppendLine("|---|---|---|---|---|")
    foreach ($f in $category.Group) {
        $cells = @($f.Title, $f.Resource, $f.Detail) | ForEach-Object { ([string]$_ -replace '[\r\n]+', ' ' -replace '\|', '/') }
        [void]$md.AppendLine("| $($f.Severity) | $($f.TimeUtc) | $($cells[0]) | $($cells[1]) | $($cells[2]) |")
    }
}
[void]$md.AppendLine("")
[void]$md.AppendLine("## Recommended response")
[void]$md.AppendLine("")
[void]$md.AppendLine("1. Preserve the relevant Defender, Activity Log and Entra evidence. If active compromise is suspected, coordinate evidence collection and timely containment with incident response.")
[void]$md.AppendLine("2. Investigate High indicators with the account owner: unexpected role assignments, run-commands, diagnostic-setting deletions and risky users.")
[void]$md.AppendLine("3. If any High indicator is unexplained, open an incident with Microsoft Support or your IR provider, then revoke sessions, rotate secrets/keys and remove unauthorized access.")
[void]$md.AppendLine("4. Close visibility gaps (diagnostic settings, Sentinel) so future scans have data.")
$md.ToString() | Set-Content -LiteralPath "${stem}.md" -Encoding utf8

Write-Host "Indicators: $($sorted.Count) (High $(@($sorted | Where-Object Severity -eq 'High').Count))"
Write-Host "Report: ${stem}.md"
Write-Host "CSV:    ${stem}_Indicators.csv"
