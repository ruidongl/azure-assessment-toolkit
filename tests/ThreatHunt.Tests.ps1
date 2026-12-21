$hunt = Join-Path (Split-Path $PSScriptRoot -Parent) 'src\Invoke-ThreatHunt.ps1'

Describe 'Threat hunt collection coverage' {
    It 'reports repeated Activity Log pagination as failed while keeping other evidence' {
        function az {
            $global:LASTEXITCODE = 0
            '{"accessToken":"mock","expires_on":4102444800}'
        }
        function Invoke-RestMethod {
            param($Uri, $Method, $Headers, $TimeoutSec, $MaximumRedirection, $ContentType, $Body)
            if ($Uri.AbsolutePath -like '*/eventtypes/*') {
                return @{ value = @(); nextLink = $Uri.AbsoluteUri }
            }
            if ($Uri.AbsolutePath -like '*/Microsoft.Security/alerts') {
                return @{ value = @(@{ properties = @{
                    severity = 'Medium'; alertDisplayName = 'Synthetic alert'; status = 'Active'; timeGeneratedUtc = [datetime]::UtcNow.AddHours(-1).ToString('o')
                } }) }
            }
            if ($Uri.AbsolutePath -like '*/Microsoft.CostManagement/query') {
                return @{ properties = @{ nextLink = 'https://management.azure.com/synthetic-next-page' } }
            }
            return @{ value = @() }
        }
        & $hunt -SubscriptionId '00000000-0000-0000-0000-000000000001' -OutDir $TestDrive -LookbackDays 1 -SkipIdentity -SkipLogAnalytics -WarningAction SilentlyContinue
        $report = Get-Content -Path (Join-Path $TestDrive 'ThreatHunt_*.md') -Raw
        $report | Should Match '\| Activity Log \| Failed \| 0 \|.*Pagination did not complete'
        $report | Should Match '\| Cost anomaly \| Failed \| 0 \| Cost Management returned additional pages'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*_ActivityCheckpoint.json').Count | Should Be 1
        @(Import-Csv -Path (Join-Path $TestDrive 'ThreatHunt_*_Indicators.csv')).Count | Should Be 1
    }

    It 'persists successful provider windows and resumes only failed windows' {
        $global:activityCalls = @{}
        $global:failSecurity = $true
        function az {
            $global:LASTEXITCODE = 0
            '{"accessToken":"mock","expires_on":4102444800}'
        }
        function Invoke-RestMethod {
            param($Uri, $Method, $Headers, $TimeoutSec, $MaximumRedirection, $ContentType, $Body)
            if ($Uri.AbsolutePath -like '*/eventtypes/*') {
                $query = [uri]::UnescapeDataString($Uri.Query)
                if ($query -notmatch "resourceProvider eq '([^']+)'") { throw 'Provider filter missing' }
                $provider = $Matches[1]
                if (-not $global:activityCalls.ContainsKey($provider)) { $global:activityCalls[$provider] = 0 }
                $global:activityCalls[$provider]++
                if ($provider -eq 'microsoft.security' -and $global:failSecurity) { throw 'Synthetic failure' }
                if ($provider -eq 'microsoft.authorization') {
                    return @{ value = @(@{ eventDataId = 'event-1'; operationName = @{ value = 'microsoft.authorization/roleassignments/write' }
                        status = @{ value = 'Succeeded' }; eventTimestamp = '2026-01-01'; resourceId = '/test'; caller = 'actor' }) }
                }
            }
            return @{ value = @() }
        }
        $first = Join-Path $TestDrive 'first'
        $second = Join-Path $TestDrive 'second'
        & $hunt -SubscriptionId '00000000-0000-0000-0000-000000000001' -OutDir $first -LookbackDays 1 -SkipIdentity -SkipLogAnalytics -WarningAction SilentlyContinue
        $report = Get-Content -Path (Join-Path $first 'ThreatHunt_*.md') -Raw
        $report | Should Match '\| Activity Log \| Partial \| 1 \|'
        $checkpoint = (Get-ChildItem -LiteralPath $first -Filter '*_ActivityCheckpoint.json').FullName
        Test-Path -LiteralPath $checkpoint | Should Be $true
        { & $hunt -SubscriptionId '00000000-0000-0000-0000-000000000001' -OutDir $second -LookbackDays 1 -ActivityWindowDays 1 -ResumeActivityFrom $checkpoint -SkipIdentity -SkipLogAnalytics } | Should Throw
        $global:failSecurity = $false
        & $hunt -SubscriptionId '00000000-0000-0000-0000-000000000001' -OutDir $second -LookbackDays 1 -ResumeActivityFrom $checkpoint -SkipIdentity -SkipLogAnalytics
        $report = Get-Content -Path (Join-Path $second 'ThreatHunt_*.md') -Raw
        $report | Should Match '\| Activity Log \| Collected \| 1 \|'
        $global:activityCalls['microsoft.security'] | Should Be 2
        $global:activityCalls['microsoft.authorization'] | Should Be 1
        @(Import-Csv -Path (Join-Path $second 'ThreatHunt_*_Indicators.csv') | Where-Object Category -eq 'Activity Log').Count | Should Be 1
        Remove-Variable activityCalls,failSecurity -Scope Global
    }
}
