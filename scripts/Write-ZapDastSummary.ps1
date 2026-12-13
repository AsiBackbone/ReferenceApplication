[CmdletBinding()]
param(
    [string]$ReportPath,

    [string]$UrlListPath,

    [ValidatePattern('^https?://[^/?#]+$')]
    [string]$AllowedOrigin = 'http://localhost:8080',

    [string]$SummaryPath,

    [string]$CanaryUrl,

    [ValidatePattern('^\d+$')]
    [string]$CanaryPluginId = '10024',

    [ValidateSet('None', 'Low', 'Medium', 'High')]
    [string]$FailOnRisk = 'None',

    [string]$SuppressionsPath,

    [ValidateSet('', 'production-unauthenticated', 'development-authenticated')]
    [string]$Environment = '',

    [switch]$SelfTest
)

# Summarizes an OWASP ZAP traditional-json report for the disposable ReferenceApplication CI hosts (#194) and
# enforces the loopback-only scan boundary. Adapted from the NCAT pilot (AsiBackbone/NetCoreApplicationTemplate#767). The script fails when the report is missing or malformed, or when the report or exported
# URL list contains any URL outside -AllowedOrigin. -UrlListPath is the plain URL list written by the ZAP export job
# (type url). When -CanaryUrl is set, the script also fails unless rule -CanaryPluginId raised an alert on that URL. The
# canary proves the passive scanner actually analyzed traffic, so an empty report cannot be mistaken for a clean
# application.
#
# Baseline dispositions: -SuppressionsPath names the reviewed JSON file (.zap/alert-suppressions.json) and -Environment
# names the scan it is applied to. Each entry names one rule, one scan environment and one anchored URL pattern, with a
# disposition, a rationale, an owner, a review-by date and a review condition. Only entries for -Environment apply, and
# an entry past its review-by date no longer suppresses anything. No entry may match a canary URL, so the canary can
# never be suppressed. The summary reports suppressed and unsuppressed instances separately.
#
# Alert gate: with -FailOnRisk set to Low, Medium or High, the script fails when any alert at or above that risk has an
# instance that no suppression covers. Alerts below the threshold are always reported and never fail. With -FailOnRisk
# None (the default) alerts are report-only.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:SuppressionEnvironments = @('production-unauthenticated', 'development-authenticated')
$script:SuppressionDispositions = @('acceptable-platform-behavior', 'scanner-limitation')
$script:SuppressionRationaleSummaries = [ordered]@{
    'framework-antiforgery-metadata' = 'Reviewed framework antiforgery metadata is not an authentication session identifier.'
    'passive-canary-form-replay' = 'The scanner replayed the synthetic passive-canary value through form-discovered URLs; the matched GET action does not consume it.'
    'local-redirect-scanner-limitation' = 'The scanner varied a local-redirect parameter that is validated as local and is not used for file access.'
}
$script:SuppressionReviewTriggerSummaries = [ordered]@{
    'antiforgery-context-changes' = 'Re-review if the reported cookie role or antiforgery-protected form context changes.'
    'canary-form-processing-changes' = 'Re-review if the passive-canary page, form topology, or scanner form processing changes.'
    'local-redirect-handling-changes' = 'Re-review if the redirect parameter, URL, scanner evidence, or application handling changes.'
}

# The passive-scan canary URLs of both CI scans. A suppression may never match one of them, for any rule.
$script:KnownCanaryUrls = @(
    'http://localhost:8080/Account/Login?password=zap-passive-canary',
    'http://localhost:8080/governance-explorer?password=zap-passive-canary'
)

$script:RiskNames = [ordered]@{
    '3' = 'High'
    '2' = 'Medium'
    '1' = 'Low'
    '0' = 'Informational'
}
$script:ConfidenceNames = [ordered]@{ '0' = 'False Positive'; '1' = 'Low'; '2' = 'Medium'; '3' = 'High'; '4' = 'Confirmed' }

function ConvertTo-MarkdownText {
    param([AllowEmptyString()][string]$Text)
    $escaped = [regex]::Replace(($Text -replace '[\r\n]+', ' '), '([\\`*_{}\[\]()#+\-.!|>])', '\$1')
    return [Net.WebUtility]::HtmlEncode($escaped)
}

function Get-SafeUrlDisplay {
    param([AllowEmptyString()][string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '(missing URL)' }
    $uri = $null
    if ([uri]::TryCreate($Url.Trim(), [UriKind]::Absolute, [ref]$uri)) {
        $authority = if ($uri.IsDefaultPort) { $uri.Host } else { "$($uri.Host):$($uri.Port)" }
        $path = if ($uri.AbsolutePath -ceq '/') { '/' } else { '/<path-redacted>' }
        return "$($uri.Scheme)://$authority$path" + $(if ([string]::IsNullOrEmpty($uri.Query)) { '' } else { '?<redacted>' })
    }
    return '(invalid URL redacted)'
}

function Get-SafeSuppressionScope {
    param([Parameter(Mandatory = $true)][string]$Pattern)
    $queryStart = $Pattern.IndexOf('\?', [StringComparison]::Ordinal)
    if ($queryStart -lt 0) { return $Pattern }
    return $Pattern.Substring(0, $queryStart) + '$ (query constrained; values omitted)'
}

function Test-InAllowedOrigin {
    param(
        [AllowEmptyString()][string]$Url,
        [Parameter(Mandatory = $true)][string]$Origin
    )

    if ([string]::IsNullOrWhiteSpace($Url)) {
        return $false
    }

    # Scheme and host are case-insensitive, so the origin comparison ignores case consistently. Only the part after
    # the origin (path, query, fragment) may be case-sensitive, and it is never compared here.
    $trimmed = $Url.Trim()
    if ([string]::Equals($trimmed, $Origin, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }

    foreach ($separator in @('/', '?', '#')) {
        if ($trimmed.StartsWith($Origin + $separator, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Get-PropertyValue {
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $InputObject) {
        return $null
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function ConvertTo-ZapSuppressionList {
    param(
        [Parameter(Mandatory = $true)][string]$SuppressionsJson,
        [Parameter(Mandatory = $true)][string]$Origin,
        [AllowEmptyCollection()][string[]]$CanaryUrls = @()
    )

    $protectedUrls = @(@($script:KnownCanaryUrls) + @($CanaryUrls) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })

    # A suppression must start with the literal authorized origin and a literal path character, and must not match
    # arbitrary paths. These probes stand in for "any other URL under the origin".
    $requiredPrefix = '^' + [System.Text.RegularExpressions.Regex]::Escape($Origin) + '/'
    $breadthProbes = @(
        "$Origin/",
        "$Origin/referenceapplication-suppression-breadth-probe",
        "$Origin/referenceapplication-suppression-breadth-probe/nested?probe=1",
        "$Origin/Zz9-breadth-probe"
    )

    try {
        $document = $SuppressionsJson | ConvertFrom-Json -Depth 16
    }
    catch {
        throw "Alert suppressions file is not valid JSON: $($_.Exception.Message)"
    }

    # The root must be an object whose only property is a 'suppressions' JSON array. Read it by plain assignment, because
    # a function return would unroll a one-element array, and an object in place of the array would pass as one entry.
    if ($document -isnot [System.Management.Automation.PSCustomObject] -or
        $null -eq $document.PSObject.Properties['suppressions']) {
        throw "Alert suppressions file must contain a 'suppressions' array."
    }

    foreach ($property in $document.PSObject.Properties) {
        if ($property.Name -cne 'suppressions') {
            throw "Alert suppressions file has unknown top-level field '$($property.Name)'."
        }
    }

    $entries = $document.PSObject.Properties['suppressions'].Value
    if ($entries -isnot [System.Array]) {
        throw "Alert suppressions file 'suppressions' must be a JSON array."
    }

    $list = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($entry in @($entries)) {
        $label = "Suppression #$index"
        if ($null -eq $entry -or $entry -isnot [System.Management.Automation.PSCustomObject]) {
            throw "$label must be an object with pluginId, environment, urlPattern, disposition, rationale, summaryRationale, owner, reviewBy, reviewCondition, and summaryReviewTrigger."
        }

        # Required and optional fields are non-empty JSON strings. Values are never coerced, so the loader and
        # RepositoryControlsTests enforce the same format.
        $requiredFields = @('pluginId', 'environment', 'urlPattern', 'disposition', 'rationale', 'summaryRationale', 'owner', 'reviewBy', 'reviewCondition', 'summaryReviewTrigger')
        $optionalFields = @('parameter', 'confidence', 'evidenceCondition')
        foreach ($property in $entry.PSObject.Properties) {
            if (@($requiredFields + $optionalFields) -cnotcontains $property.Name) {
                throw "$label has unknown field '$($property.Name)'."
            }
        }

        $values = @{}
        foreach ($field in $requiredFields) {
            # Read the property by plain assignment: a function return or an if-expression would unroll a one-element
            # array into its item and let it pass as a string.
            $property = $entry.PSObject.Properties[$field]
            $value = $null
            if ($null -ne $property) {
                $value = $property.Value
            }

            if ($null -eq $value) {
                throw "$label is missing required field '$field'."
            }

            if ($value -isnot [string]) {
                throw "$label field '$field' must be a JSON string, not $($value.GetType().Name)."
            }

            if ([string]::IsNullOrWhiteSpace($value)) {
                throw "$label is missing required field '$field'."
            }

            $values[$field] = $value.Trim()
        }

        foreach ($field in $optionalFields) {
            $property = $entry.PSObject.Properties[$field]
            if ($null -ne $property) {
                if ($property.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($property.Value)) {
                    throw "$label optional field '$field' must be a non-empty JSON string when present."
                }
                $values[$field] = $property.Value.Trim()
            }
        }

        if ($values.pluginId -notmatch '^\d+$') {
            throw "$label has non-numeric pluginId '$($values.pluginId)'."
        }

        if ($script:SuppressionEnvironments -cnotcontains $values.environment) {
            throw "$label environment must be one of $($script:SuppressionEnvironments -join ', '): '$($values.environment)'."
        }

        if ($script:SuppressionDispositions -cnotcontains $values.disposition) {
            throw "$label disposition must be one of $($script:SuppressionDispositions -join ', '): '$($values.disposition)'."
        }
        if ($script:SuppressionRationaleSummaries.Keys -cnotcontains $values.summaryRationale) {
            throw "$label summaryRationale must be one of $($script:SuppressionRationaleSummaries.Keys -join ', '): '$($values.summaryRationale)'."
        }
        if ($script:SuppressionReviewTriggerSummaries.Keys -cnotcontains $values.summaryReviewTrigger) {
            throw "$label summaryReviewTrigger must be one of $($script:SuppressionReviewTriggerSummaries.Keys -join ', '): '$($values.summaryReviewTrigger)'."
        }
        if ($values.ContainsKey('confidence') -and $script:ConfidenceNames.Values -cnotcontains $values.confidence) {
            throw "$label confidence must be one of $($script:ConfidenceNames.Values -join ', '): '$($values.confidence)'."
        }
        if ($values.ContainsKey('evidenceCondition') -and $values.evidenceCondition -cne 'empty') {
            throw "$label evidenceCondition must be 'empty'."
        }

        $reviewBy = [datetime]::MinValue
        if ($values.reviewBy -notmatch '^\d{4}-\d{2}-\d{2}$' -or
            -not [datetime]::TryParseExact(
                $values.reviewBy,
                'yyyy-MM-dd',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::None,
                [ref]$reviewBy)) {
            throw "$label reviewBy must be a calendar date in the form yyyy-MM-dd: '$($values.reviewBy)'."
        }

        # Narrow by construction: anchored at both ends, rooted at the literal authorized origin, and naming exactly one
        # literal URL path. Only the query string, after an escaped \?, may use regular-expression syntax.
        $pattern = $values.urlPattern
        if (-not $pattern.StartsWith('^') -or -not $pattern.EndsWith('$') -or $pattern.EndsWith('\$')) {
            throw "$label urlPattern must be anchored with ^ and `$: '$pattern'."
        }

        if (-not $pattern.StartsWith($requiredPrefix, [System.StringComparison]::Ordinal) -or
            $pattern.Length -le $requiredPrefix.Length -or
            $pattern[$requiredPrefix.Length] -notmatch '[A-Za-z0-9_~-]') {
            throw "$label urlPattern must start with the literal origin '$requiredPrefix' followed by a literal path character: '$pattern'."
        }

        $body = $pattern.Substring($requiredPrefix.Length, $pattern.Length - $requiredPrefix.Length - 1)
        $queryStart = $body.IndexOf('\?', [System.StringComparison]::Ordinal)
        $pathPart = if ($queryStart -ge 0) { $body.Substring(0, $queryStart) } else { $body }
        if ($pathPart -notmatch '^(?:[A-Za-z0-9_~%/-]|\\[.\-])+$') {
            throw "$label urlPattern must name one literal URL path: only letters, digits, '/', '_', '~', '%', '-', and escaped '\.' or '\-' are allowed before an optional '\?' query part: '$pattern'."
        }

        # Alternation would let a second branch escape the literal path, so an unescaped | is never allowed.
        if ($pattern -match '(?<!\\)(?:\\\\)*\|') {
            throw "$label urlPattern must not use alternation (|): '$pattern'."
        }

        try {
            $regex = [System.Text.RegularExpressions.Regex]::new(
                $pattern,
                [System.Text.RegularExpressions.RegexOptions]::CultureInvariant,
                [TimeSpan]::FromSeconds(1))
        }
        catch {
            throw "$label urlPattern is not a valid regular expression: $($_.Exception.Message)"
        }

        foreach ($probe in $breadthProbes) {
            if ($regex.IsMatch($probe)) {
                throw "$label urlPattern is too broad: it matches '$probe'. Name a specific URL path: '$pattern'."
            }
        }

        # The passive-scan canary proves the scanner analyzed traffic. Suppressing it, or anything else on its URL, could
        # hide a scanner that did nothing, so no suppression for any rule may match a canary URL.
        foreach ($canary in $protectedUrls) {
            if ($regex.IsMatch($canary)) {
                throw "$label urlPattern matches the passive-scan canary URL '$canary'. The canary can never be suppressed: '$pattern'."
            }
        }

        $list.Add([pscustomobject]@{
                Index           = $index
                PluginId        = $values.pluginId
                Environment     = $values.environment
                UrlPattern      = $pattern
                Regex           = $regex
                Disposition     = $values.disposition
                Rationale       = $values.rationale
                SummaryRationale = $script:SuppressionRationaleSummaries[$values.summaryRationale]
                Owner           = $values.owner
                ReviewBy        = $reviewBy.Date
                ReviewCondition = $values.reviewCondition
                SummaryReviewTrigger = $script:SuppressionReviewTriggerSummaries[$values.summaryReviewTrigger]
                Parameter       = if ($values.ContainsKey('parameter')) { $values.parameter } else { $null }
                Confidence      = if ($values.ContainsKey('confidence')) { $values.confidence } else { $null }
                EvidenceCondition = if ($values.ContainsKey('evidenceCondition')) { $values.evidenceCondition } else { $null }
            })
        $index++
    }

    return , $list.ToArray()
}

function Get-ZapDastResult {
    param(
        [Parameter(Mandatory = $true)][string]$ReportJson,
        [AllowEmptyCollection()][string[]]$UrlList = @(),
        [Parameter(Mandatory = $true)][string]$Origin,
        [string]$CanaryUrl,
        [string]$CanaryPluginId = '10024',
        [ValidateSet('None', 'Low', 'Medium', 'High')][string]$FailOnRisk = 'None',
        [AllowEmptyCollection()][object[]]$Suppressions = @(),
        [string]$Environment = '',
        [datetime]$Today = [datetime]::UtcNow.Date
    )

    if (@($Suppressions).Count -gt 0 -and [string]::IsNullOrWhiteSpace($Environment)) {
        throw 'Suppressions are scoped to a scan environment, so -Environment is required when suppressions are supplied.'
    }

    # Only entries for this scan's environment apply. An entry past its review-by date is reported but suppresses nothing.
    $environmentSuppressions = @($Suppressions | Where-Object { $_.Environment -ceq $Environment })
    $expiredSuppressions = @($environmentSuppressions | Where-Object { $_.ReviewBy -lt $Today.Date })
    $Suppressions = @($environmentSuppressions | Where-Object { $_.ReviewBy -ge $Today.Date })

    $canaryDetected = $false
    $totalInstanceCount = 0
    $suppressedInstanceCount = 0
    $failOnRiskCode = switch ($FailOnRisk) {
        'Low' { 1 }
        'Medium' { 2 }
        'High' { 3 }
        default { [int]::MaxValue }
    }

    $suppressionMatches = @{}
    foreach ($suppression in $Suppressions) {
        $suppressionMatches[$suppression.Index] = 0
    }

    $gateViolations = [System.Collections.Generic.List[object]]::new()

    try {
        $report = $ReportJson | ConvertFrom-Json -Depth 64
    }
    catch {
        throw "ZAP report is not valid JSON: $($_.Exception.Message)"
    }

    $sites = Get-PropertyValue -InputObject $report -Name 'site'
    if ($null -eq $sites) {
        throw 'ZAP report does not contain a site list.'
    }

    $scopeViolations = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    $alerts = [System.Collections.Generic.List[object]]::new()
    $counts = [ordered]@{}
    foreach ($riskName in $script:RiskNames.Values) {
        $counts[$riskName] = [pscustomobject]@{ Detected = 0; Suppressed = 0; Unsuppressed = 0 }
    }

    foreach ($site in @($sites)) {
        $siteName = [string](Get-PropertyValue -InputObject $site -Name '@name')
        if (-not (Test-InAllowedOrigin -Url $siteName -Origin $Origin)) {
            [void]$scopeViolations.Add("report site: $(Get-SafeUrlDisplay -Url $siteName)")
        }

        foreach ($alert in @(Get-PropertyValue -InputObject $site -Name 'alerts')) {
            if ($null -eq $alert) {
                continue
            }

            $riskCode = [string](Get-PropertyValue -InputObject $alert -Name 'riskcode')
            $riskName = $script:RiskNames[$riskCode]
            if ($null -eq $riskName) {
                throw "ZAP alert '$(Get-PropertyValue -InputObject $alert -Name 'name')' has unknown riskcode '$riskCode'."
            }

            $pluginId = [string](Get-PropertyValue -InputObject $alert -Name 'pluginid')
            if ($pluginId -notmatch '^\d+$') {
                throw 'ZAP alert pluginid must be a numeric rule ID.'
            }
            $alertName = [string](Get-PropertyValue -InputObject $alert -Name 'name')
            $instances = @(@(Get-PropertyValue -InputObject $alert -Name 'instances') | Where-Object { $null -ne $_ })
            $suppressedCount = 0
            $scannerCheckCount = 0
            foreach ($instance in $instances) {
                $uri = [string](Get-PropertyValue -InputObject $instance -Name 'uri')
                if (-not (Test-InAllowedOrigin -Url $uri -Origin $Origin)) {
                    [void]$scopeViolations.Add("alert instance: $(Get-SafeUrlDisplay -Url $uri)")
                }

                $onCanaryUrl = -not [string]::IsNullOrWhiteSpace($CanaryUrl) -and
                    [string]::Equals($uri.Trim(), $CanaryUrl.Trim(), [System.StringComparison]::OrdinalIgnoreCase)
                if ($onCanaryUrl -and $pluginId -eq $CanaryPluginId) {
                    $canaryDetected = $true
                    $scannerCheckCount++
                }

                # Defense in depth: the loader already rejects patterns that match a canary URL.
                if ($onCanaryUrl) {
                    continue
                }

                foreach ($suppression in $Suppressions) {
                    if ($suppression.PluginId -ne $pluginId -or -not $suppression.Regex.IsMatch($uri.Trim())) { continue }
                    $requiredParameter = Get-PropertyValue -InputObject $suppression -Name 'Parameter'
                    $requiredConfidence = Get-PropertyValue -InputObject $suppression -Name 'Confidence'
                    $evidenceCondition = Get-PropertyValue -InputObject $suppression -Name 'EvidenceCondition'
                    if ($null -ne $requiredParameter) {
                        $parameter = $instance.PSObject.Properties['param']
                        if ($null -eq $parameter -or $parameter.Value -isnot [string] -or [string]$parameter.Value -cne $requiredParameter) { continue }
                    }
                    if ($null -ne $requiredConfidence) {
                        $confidence = $alert.PSObject.Properties['confidence']
                        $confidenceName = if ($null -eq $confidence) { $null } else { $script:ConfidenceNames[[string]$confidence.Value] }
                        if ($null -eq $confidenceName -or $confidenceName -cne $requiredConfidence) { continue }
                    }
                    if ($evidenceCondition -ceq 'empty') {
                        $evidence = $instance.PSObject.Properties['evidence']
                        if ($null -eq $evidence -or $evidence.Value -isnot [string] -or -not [string]::IsNullOrEmpty([string]$evidence.Value)) { continue }
                    }
                    $suppressionMatches[$suppression.Index]++
                    $suppressedCount++
                    break
                }
            }

            $countValue = Get-PropertyValue -InputObject $alert -Name 'count'
            $instanceCount = if ($null -ne $countValue -and "$countValue" -match '^\d+$') { [int]$countValue } else { $instances.Count }

            # Only listed instances can be shown to be suppressed. Any instance the count reports but the report does not
            # list (or an alert with no listed instances at all) is treated as unsuppressed.
            $totalInstances = [Math]::Max([Math]::Max($instanceCount, $instances.Count), 1)
            $unsuppressedCount = $totalInstances - $suppressedCount
            $totalInstanceCount += $totalInstances
            $suppressedInstanceCount += $suppressedCount

            if ([int]$riskCode -ge $failOnRiskCode -and $unsuppressedCount -gt 0) {
                $gateViolations.Add([pscustomobject]@{
                        Risk         = $riskName
                        PluginId     = $pluginId
                        Name         = $alertName
                        Unsuppressed = $unsuppressedCount
                    })
            }

            $counts[$riskName].Detected += $totalInstances
            $counts[$riskName].Suppressed += $suppressedCount
            $counts[$riskName].Unsuppressed += $unsuppressedCount
            $alerts.Add([pscustomobject]@{
                    RiskCode     = [int]$riskCode
                    Risk         = $riskName
                    PluginId     = $pluginId
                    Name         = $alertName
                    Instances    = $totalInstances
                    Suppressed   = $suppressedCount
                    Unsuppressed = $unsuppressedCount
                    ScannerChecks = $scannerCheckCount
                })
        }
    }

    foreach ($line in $UrlList) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        if (-not (Test-InAllowedOrigin -Url $line -Origin $Origin)) {
            [void]$scopeViolations.Add("requested URL: $(Get-SafeUrlDisplay -Url $line.Trim())")
        }
    }

    $sortedAlerts = @($alerts | Sort-Object -Property @{ Expression = 'RiskCode'; Descending = $true }, PluginId, Name)

    $unsuppressedAtThreshold = 0
    foreach ($violation in $gateViolations) { $unsuppressedAtThreshold += $violation.Unsuppressed }
    $passed = $scopeViolations.Count -eq 0 -and ([string]::IsNullOrWhiteSpace($CanaryUrl) -or $canaryDetected) -and $gateViolations.Count -eq 0
    return [pscustomobject]@{
        ZapVersion        = [string](Get-PropertyValue -InputObject $report -Name '@version')
        Counts            = $counts
        Alerts            = $sortedAlerts
        RequestedUrlCount = @($UrlList | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
        ScopeViolations   = @($scopeViolations)
        CanaryUrl         = $CanaryUrl
        CanaryPluginId    = $CanaryPluginId
        CanaryDetected    = $canaryDetected
        FailOnRisk        = $FailOnRisk
        GateViolations    = @($gateViolations)
        UnsuppressedAtThreshold = $unsuppressedAtThreshold
        Passed            = $passed
        Environment       = $Environment
        InstanceCount     = $totalInstanceCount
        SuppressedCount   = $suppressedInstanceCount
        UnsuppressedCount = $totalInstanceCount - $suppressedInstanceCount
        SuppressionCount  = @($Suppressions).Count
        UnusedSuppressions = @($Suppressions | Where-Object { $suppressionMatches[$_.Index] -eq 0 })
        AppliedSuppressions = @($Suppressions | Where-Object { $suppressionMatches[$_.Index] -gt 0 } | ForEach-Object { [pscustomobject]@{ Suppression = $_; Matched = $suppressionMatches[$_.Index] } })
        ExpiredSuppressions = $expiredSuppressions
    }
}

function ConvertTo-ZapDastMarkdown {
    param(
        [Parameter(Mandatory = $true)][object]$Result,
        [Parameter(Mandatory = $true)][string]$Origin
    )

    $enforcing = $Result.FailOnRisk -ne 'None'
    $builder = [System.Text.StringBuilder]::new()
    [void]$builder.AppendLine("### OWASP ZAP DAST gate: $(ConvertTo-MarkdownText -Text $Result.Environment)")
    [void]$builder.AppendLine()
    [void]$builder.AppendLine("- Target: ``$(ConvertTo-MarkdownText -Text $Origin)`` (disposable ReferenceApplication CI host, loopback only)")
    [void]$builder.AppendLine("- Overall gate verdict: **$(if ($Result.Passed) { 'PASSED' } else { 'FAILED' })**")
    [void]$builder.AppendLine("- Configured threshold: **$($Result.FailOnRisk)**")
    [void]$builder.AppendLine("- Unsuppressed instances at or above threshold: **$($Result.UnsuppressedAtThreshold)**")
    if (-not [string]::IsNullOrWhiteSpace($Result.ZapVersion)) {
        [void]$builder.AppendLine("- ZAP version: $($Result.ZapVersion)")
    }

    [void]$builder.AppendLine("- Requested URLs: $($Result.RequestedUrlCount)")
    if ($Result.ScopeViolations.Count -eq 0) {
        [void]$builder.AppendLine('- Scope guard: **PASSED** (no URL outside the authorized origin)')
    }
    else {
        [void]$builder.AppendLine("- Scope guard: **FAILED** ($($Result.ScopeViolations.Count) out-of-scope URL(s))")
    }

    if (-not [string]::IsNullOrWhiteSpace($Result.CanaryUrl)) {
        if ($Result.CanaryDetected) {
            [void]$builder.AppendLine("- Scanner check: **DETECTED** (rule $($Result.CanaryPluginId) on the designated canary)")
        }
        else {
            [void]$builder.AppendLine("- Scanner check: **MISSING** (rule $($Result.CanaryPluginId) did not fire on the designated canary)")
        }
    }

    if (-not $enforcing) {
        [void]$builder.AppendLine('- Alert gate: off. Alerts are reported for triage and do not fail the job.')
    }
    elseif ($Result.GateViolations.Count -eq 0) {
        [void]$builder.AppendLine("- Alert gate: passed (no unsuppressed $($Result.FailOnRisk) or higher alert; lower risks are report-only)")
    }
    else {
        [void]$builder.AppendLine("- Alert gate: **failed** ($($Result.GateViolations.Count) alert type(s) at $($Result.FailOnRisk) or higher with unsuppressed instances)")
    }

    $unusedCount = @($Result.UnusedSuppressions).Count
    $expiredCount = @($Result.ExpiredSuppressions).Count
    $environmentLabel = if ([string]::IsNullOrWhiteSpace($Result.Environment)) { 'none' } else { "``$($Result.Environment)``" }
    [void]$builder.AppendLine("- Baseline dispositions ($environmentLabel): $($Result.SuppressionCount) in force, $unusedCount unused, $expiredCount past review-by date")
    [void]$builder.AppendLine("- Alert instances: $($Result.InstanceCount) total, $($Result.SuppressedCount) suppressed, $($Result.UnsuppressedCount) unsuppressed")
    [void]$builder.AppendLine()
    [void]$builder.AppendLine('| Risk | Detected | Suppressed | Unsuppressed |')
    [void]$builder.AppendLine('|:---|---:|---:|---:|')
    foreach ($entry in $Result.Counts.GetEnumerator()) {
        [void]$builder.AppendLine("| $($entry.Key) | $($entry.Value.Detected) | $($entry.Value.Suppressed) | $($entry.Value.Unsuppressed) |")
    }

    if ($Result.Alerts.Count -gt 0) {
        [void]$builder.AppendLine()
        [void]$builder.AppendLine('| Risk | Rule | Alert | Instances | Suppressed | Unsuppressed | Scanner check |')
        [void]$builder.AppendLine('|:---|:---|:---|---:|---:|---:|---:|')
        foreach ($alert in $Result.Alerts) {
            $name = ConvertTo-MarkdownText -Text $alert.Name
            [void]$builder.AppendLine("| $($alert.Risk) | $($alert.PluginId) | $name | $($alert.Instances) | $($alert.Suppressed) | $($alert.Unsuppressed) | $($alert.ScannerChecks) |")
        }
    }

    if ($Result.AppliedSuppressions.Count -gt 0) {
        [void]$builder.AppendLine()
        [void]$builder.AppendLine('Applied reviewed dispositions:')
        foreach ($applied in $Result.AppliedSuppressions) {
            $suppression = $applied.Suppression
            $scope = ConvertTo-MarkdownText -Text (Get-SafeSuppressionScope -Pattern $suppression.UrlPattern)
            $conditions = @()
            if ($null -ne $suppression.Parameter) { $conditions += "parameter must remain $(ConvertTo-MarkdownText -Text $suppression.Parameter)" }
            if ($null -ne $suppression.Confidence) { $conditions += "confidence must remain $(ConvertTo-MarkdownText -Text $suppression.Confidence)" }
            if ($suppression.EvidenceCondition -ceq 'empty') { $conditions += 'evidence must remain present and empty' }
            $conditionText = if ($conditions.Count -gt 0) { " Conditions: $($conditions -join '; ')." } else { '' }
            # Free-form rationale and review-condition text remain in the reviewed baseline but never enter the CI
            # summary. Only allowlisted codes resolved to script-owned text above may be rendered here.
            [void]$builder.AppendLine("- Rule $($suppression.PluginId), category $(ConvertTo-MarkdownText -Text $suppression.Disposition), ``$scope``: $($applied.Matched) instance(s) suppressed. Rationale: $(ConvertTo-MarkdownText -Text $suppression.SummaryRationale) Owner: $(ConvertTo-MarkdownText -Text $suppression.Owner); review by $($suppression.ReviewBy.ToString('yyyy-MM-dd')). Review trigger: $(ConvertTo-MarkdownText -Text $suppression.SummaryReviewTrigger)$conditionText")
        }
    }

    if ($Result.GateViolations.Count -gt 0) {
        [void]$builder.AppendLine()
        [void]$builder.AppendLine('Alerts failing the gate:')
        [void]$builder.AppendLine()
        foreach ($violation in $Result.GateViolations) {
            $name = ConvertTo-MarkdownText -Text $violation.Name
            [void]$builder.AppendLine("- $($violation.Risk) rule $($violation.PluginId) ($name): $($violation.Unsuppressed) unsuppressed instance(s)")
        }
    }

    if ($unusedCount -gt 0) {
        [void]$builder.AppendLine()
        [void]$builder.AppendLine('Unused dispositions (review and remove when the review condition is met):')
        [void]$builder.AppendLine()
        foreach ($suppression in $Result.UnusedSuppressions) {
            [void]$builder.AppendLine("- rule $($suppression.PluginId) ``$(ConvertTo-MarkdownText -Text (Get-SafeSuppressionScope -Pattern $suppression.UrlPattern))`` (owner: $(ConvertTo-MarkdownText -Text $suppression.Owner))")
        }
    }

    if ($expiredCount -gt 0) {
        [void]$builder.AppendLine()
        [void]$builder.AppendLine('Dispositions past their review-by date (no longer applied; review, then renew or remove):')
        [void]$builder.AppendLine()
        foreach ($suppression in $Result.ExpiredSuppressions) {
            [void]$builder.AppendLine("- rule $($suppression.PluginId) ``$(ConvertTo-MarkdownText -Text (Get-SafeSuppressionScope -Pattern $suppression.UrlPattern))`` (owner: $(ConvertTo-MarkdownText -Text $suppression.Owner), review by $($suppression.ReviewBy.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)))")
        }
    }

    if ($Result.ScopeViolations.Count -gt 0) {
        [void]$builder.AppendLine()
        [void]$builder.AppendLine('Out-of-scope URLs:')
        [void]$builder.AppendLine()
        foreach ($violation in $Result.ScopeViolations) {
            [void]$builder.AppendLine("- $(ConvertTo-MarkdownText -Text $violation)")
        }
    }

    return $builder.ToString()
}

function Invoke-SelfTest {
    $origin = 'http://localhost:8080'
    $failures = [System.Collections.Generic.List[string]]::new()

    function Assert-True {
        param([bool]$Condition, [string]$Message)
        if (-not $Condition) {
            $failures.Add($Message)
        }
    }

    # Suppression fixtures name only the fields under test. This completes each entry with a valid environment,
    # disposition and review-by date, so a rejected fixture fails for the reason it was written for.
    $fixtureEnvironment = 'development-authenticated'
    $fixtureToday = [datetime]::new(2027, 1, 15)
    $fixtureFields = '"environment": "development-authenticated", "disposition": "scanner-limitation", "summaryRationale": "local-redirect-scanner-limitation", "reviewBy": "2027-06-30", "summaryReviewTrigger": "local-redirect-handling-changes", '

    function Read-SuppressionFixture {
        param([string]$SuppressionsJson)
        $completed = $SuppressionsJson -replace '"reviewCondition"', ($fixtureFields + '"reviewCondition"')
        return , (ConvertTo-ZapSuppressionList -Origin $origin -SuppressionsJson $completed)
    }

    Assert-True (Test-InAllowedOrigin -Url 'http://localhost:8080' -Origin $origin) 'Bare origin must be in scope.'
    Assert-True (Test-InAllowedOrigin -Url 'http://localhost:8080/health/live' -Origin $origin) 'Origin path must be in scope.'
    Assert-True (Test-InAllowedOrigin -Url 'http://localhost:8080?x=1' -Origin $origin) 'Origin query must be in scope.'
    Assert-True (-not (Test-InAllowedOrigin -Url 'http://localhost:80801/' -Origin $origin)) 'Port prefix must be out of scope.'
    Assert-True (-not (Test-InAllowedOrigin -Url 'http://localhost:8080.example.com/' -Origin $origin)) 'Host prefix must be out of scope.'
    Assert-True (-not (Test-InAllowedOrigin -Url 'https://localhost:8080/' -Origin $origin)) 'Scheme change must be out of scope.'
    Assert-True (-not (Test-InAllowedOrigin -Url 'https://login.example.com/authorize' -Origin $origin)) 'External host must be out of scope.'
    Assert-True (-not (Test-InAllowedOrigin -Url '' -Origin $origin)) 'Empty URL must be out of scope.'
    Assert-True (Test-InAllowedOrigin -Url 'HTTP://LOCALHOST:8080' -Origin $origin) 'Bare origin must match regardless of case.'
    Assert-True (Test-InAllowedOrigin -Url 'HTTP://LocalHost:8080/Account/Login' -Origin $origin) 'Origin path must match regardless of origin case.'
    Assert-True (-not (Test-InAllowedOrigin -Url 'HTTP://LOCALHOST:80801' -Origin $origin)) 'Case-insensitive matching must not admit a port prefix.'

    $cleanReport = @'
{
  "@programName": "ZAP",
  "@version": "2.17.0",
  "site": [
    {
      "@name": "http://localhost:8080",
      "alerts": [
        { "pluginid": "10049", "name": "Storable and Cacheable Content", "riskcode": "0", "count": "2",
          "instances": [ { "uri": "http://localhost:8080/" }, { "uri": "http://localhost:8080/health/live" } ] },
        { "pluginid": "10038", "name": "Content Security Policy | Test", "riskcode": "2", "count": "1",
          "instances": [ { "uri": "http://localhost:8080/Account/Login" } ] }
      ]
    }
  ]
}
'@
    $clean = Get-ZapDastResult -ReportJson $cleanReport -UrlList @('http://localhost:8080/', 'http://localhost:8080/robots.txt', '') -Origin $origin
    Assert-True ($clean.ScopeViolations.Count -eq 0) 'Clean report must have no scope violations.'
    Assert-True ($clean.Counts['Medium'].Detected -eq 1) 'Clean report must count one Medium instance.'
    Assert-True ($clean.Counts['Informational'].Detected -eq 2) 'Clean report must count two Informational instances.'
    Assert-True ($clean.Counts['High'].Detected -eq 0) 'Clean report must count zero High instances.'
    Assert-True ($clean.Alerts[0].Risk -eq 'Medium') 'Alerts must be ordered by descending risk.'
    Assert-True ($clean.RequestedUrlCount -eq 2) 'Blank URL-list lines must be ignored.'
    $markdown = ConvertTo-ZapDastMarkdown -Result $clean -Origin $origin
    Assert-True ($markdown.Contains('Scope guard: **PASSED**')) 'Clean summary must report the scope guard as passed.'
    Assert-True ($markdown.Contains('- Target: `http://localhost:8080` (disposable ReferenceApplication CI host, loopback only)')) 'Summary must name the disposable ReferenceApplication CI host as the target.'
    Assert-True ($markdown.Contains('Content Security Policy \| Test')) 'Summary must escape table pipes in alert names.'

    $invalidPluginIdRejected = $false
    try {
        [void](Get-ZapDastResult -ReportJson $cleanReport.Replace('"pluginid": "10049"', '"pluginid": "10049|injected"') -UrlList @($origin) -Origin $origin)
    }
    catch {
        $invalidPluginIdRejected = $_.Exception.Message -ceq 'ZAP alert pluginid must be a numeric rule ID.'
    }
    Assert-True $invalidPluginIdRejected 'A report-supplied rule ID with Markdown content must be rejected without echoing it.'

    $leakyReport = @'
{
  "site": [
    { "@name": "http://localhost:8080", "alerts": [
        { "pluginid": "1", "name": "x", "riskcode": "1", "instances": [ { "uri": "https://idp.example.com/cb" } ] } ] },
    { "@name": "https://idp.example.com", "alerts": [] }
  ]
}
'@
    $leaky = Get-ZapDastResult -ReportJson $leakyReport -UrlList @('https://cdn.example.net/x.js') -Origin $origin
    Assert-True ($leaky.ScopeViolations.Count -eq 3) "Leaky report must report 3 scope violations, found $($leaky.ScopeViolations.Count)."
    Assert-True ((ConvertTo-ZapDastMarkdown -Result $leaky -Origin $origin).Contains('Scope guard: **FAILED**')) 'Leaky summary must report failure.'

    foreach ($invalid in @('not json', '{ "@version": "2.17.0" }', '{ "site": [ { "@name": "http://localhost:8080", "alerts": [ { "riskcode": "9" } ] } ] }')) {
        $threw = $false
        try {
            [void](Get-ZapDastResult -ReportJson $invalid -Origin $origin)
        }
        catch {
            $threw = $true
        }

        Assert-True $threw "Malformed report must throw: $invalid"
    }

    $empty = Get-ZapDastResult -ReportJson '{ "site": [ { "@name": "http://localhost:8080", "alerts": [] } ] }' -Origin $origin
    Assert-True ($empty.Alerts.Count -eq 0) 'Report without alerts must produce no alert rows.'

    $canaryUrl = 'http://localhost:8080/Account/Login?password=zap-passive-canary'
    $canaryReport = @'
{
  "site": [ { "@name": "http://localhost:8080", "alerts": [
    { "pluginid": "10024", "name": "Information Disclosure - Sensitive Information in URL", "riskcode": "0",
      "instances": [ { "uri": "http://localhost:8080/Account/Login?password=zap-passive-canary" } ] } ] } ]
}
'@
    $withCanary = Get-ZapDastResult -ReportJson $canaryReport -Origin $origin -CanaryUrl $canaryUrl
    Assert-True $withCanary.CanaryDetected 'Canary alert on the canary URL must be detected.'
    Assert-True ((ConvertTo-ZapDastMarkdown -Result $withCanary -Origin $origin).Contains('Scanner check: **DETECTED**')) 'Summary must report a detected scanner check.'

    $silent = Get-ZapDastResult -ReportJson '{ "site": [ { "@name": "http://localhost:8080", "alerts": [] } ] }' -Origin $origin -CanaryUrl $canaryUrl
    Assert-True (-not $silent.CanaryDetected) 'An empty report must not satisfy the canary.'
    Assert-True ((ConvertTo-ZapDastMarkdown -Result $silent -Origin $origin).Contains('Scanner check: **MISSING**')) 'Summary must report a missing scanner check.'

    $wrongRule = Get-ZapDastResult -ReportJson ($canaryReport -replace '"10024"', '"10049"') -Origin $origin -CanaryUrl $canaryUrl
    Assert-True (-not $wrongRule.CanaryDetected) 'A different rule on the canary URL must not satisfy the canary.'

    $wrongUrl = Get-ZapDastResult -ReportJson ($canaryReport -replace 'zap-passive-canary', 'other') -Origin $origin -CanaryUrl $canaryUrl
    Assert-True (-not $wrongUrl.CanaryDetected) 'The canary rule on another URL must not satisfy the canary.'

    Assert-True (-not ((ConvertTo-ZapDastMarkdown -Result $empty -Origin $origin).Contains('Scanner check:'))) 'Summary must omit the scanner-check line when no canary is configured.'

    # Alert gate. Mirrors the insecure-headers regression fixture: Medium CSP and anti-clickjacking alerts.
    $gateReport = @'
{
  "site": [ { "@name": "http://localhost:8080", "alerts": [
    { "pluginid": "10038", "name": "Content Security Policy (CSP) Header Not Set", "riskcode": "2", "count": "2",
      "instances": [ { "uri": "http://localhost:8080/Account/Login" }, { "uri": "http://localhost:8080/robots.txt" } ] },
    { "pluginid": "10021", "name": "X-Content-Type-Options Header Missing", "riskcode": "1", "count": "1",
      "instances": [ { "uri": "http://localhost:8080/css/landing.css" } ] },
    { "pluginid": "10024", "name": "Information Disclosure - Sensitive Information in URL", "riskcode": "0", "count": "1",
      "instances": [ { "uri": "http://localhost:8080/Account/Login?password=zap-passive-canary" } ] } ] } ]
}
'@
    $reportOnly = Get-ZapDastResult -ReportJson $gateReport -Origin $origin
    Assert-True ($reportOnly.GateViolations.Count -eq 0) 'FailOnRisk None must never produce gate violations.'
    Assert-True ((ConvertTo-ZapDastMarkdown -Result $reportOnly -Origin $origin).Contains('Alert gate: off')) 'Report-only summary must say the gate is off.'

    $mediumGate = Get-ZapDastResult -ReportJson $gateReport -Origin $origin -FailOnRisk Medium
    Assert-True ($mediumGate.GateViolations.Count -eq 1) "An unsuppressed Medium alert must fail a Medium gate (found $($mediumGate.GateViolations.Count))."
    Assert-True ($mediumGate.GateViolations[0].PluginId -eq '10038' -and $mediumGate.GateViolations[0].Unsuppressed -eq 2) 'The Medium gate must report both unsuppressed CSP instances.'
    $mediumMarkdown = ConvertTo-ZapDastMarkdown -Result $mediumGate -Origin $origin
    Assert-True ($mediumMarkdown.Contains('Alert gate: **failed**') -and $mediumMarkdown.Contains('Alerts failing the gate:')) 'A failing gate must be visible in the summary.'

    $highGate = Get-ZapDastResult -ReportJson $gateReport -Origin $origin -FailOnRisk High
    Assert-True ($highGate.GateViolations.Count -eq 0) 'A Medium alert must not fail a High gate.'

    $highReport = $gateReport -replace '"pluginid": "10038", "name": "Content Security Policy \(CSP\) Header Not Set", "riskcode": "2"', '"pluginid": "40012", "name": "Cross Site Scripting (Reflected)", "riskcode": "3"'
    Assert-True ($highReport -ne $gateReport) 'The High fixture must replace the Medium alert.'
    $highOnHigh = Get-ZapDastResult -ReportJson $highReport -Origin $origin -FailOnRisk High
    Assert-True ($highOnHigh.GateViolations.Count -eq 1 -and $highOnHigh.GateViolations[0].Risk -eq 'High' -and $highOnHigh.GateViolations[0].Unsuppressed -eq 2) 'An unsuppressed High alert must fail a High gate.'
    $highOnMedium = Get-ZapDastResult -ReportJson $highReport -Origin $origin -FailOnRisk Medium
    Assert-True ($highOnMedium.GateViolations.Count -eq 1 -and $highOnMedium.GateViolations[0].PluginId -eq '40012') 'An unsuppressed High alert must fail the Medium gate used in CI.'
    $lowGate = Get-ZapDastResult -ReportJson $gateReport -Origin $origin -FailOnRisk Low
    Assert-True ($lowGate.GateViolations.Count -eq 2) 'A Low gate must also catch the Low alert but never Informational ones.'

    $narrow = Read-SuppressionFixture -SuppressionsJson @'
{ "suppressions": [
  { "pluginId": "10038", "urlPattern": "^http://localhost:8080/robots\\.txt$", "rationale": "Plain-text file; CSP does not apply.",
    "owner": "maintainers", "reviewCondition": "Revisit if robots.txt becomes HTML." },
  { "pluginId": "10098", "urlPattern": "^http://localhost:8080/unused$", "rationale": "Unused example.",
    "owner": "maintainers", "reviewCondition": "Remove when unused." } ] }
'@
    $partial = Get-ZapDastResult -ReportJson $gateReport -Origin $origin -FailOnRisk Medium -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $narrow
    Assert-True ($partial.GateViolations.Count -eq 1 -and $partial.GateViolations[0].Unsuppressed -eq 1) 'A suppression covering one instance must leave the other instance failing the gate.'
    Assert-True (@($partial.UnusedSuppressions).Count -eq 1 -and $partial.UnusedSuppressions[0].PluginId -eq '10098') 'Suppressions that match nothing must be reported as unused.'
    Assert-True ((ConvertTo-ZapDastMarkdown -Result $partial -Origin $origin).Contains('| Medium | 10038 | Content Security Policy \(CSP\) Header Not Set | 2 | 1 | 1 | 0 |')) 'The summary must show suppressed and unsuppressed instance counts.'

    $both = Read-SuppressionFixture -SuppressionsJson @'
{ "suppressions": [
  { "pluginId": "10038", "urlPattern": "^http://localhost:8080/robots\\.txt$", "rationale": "Fixture only.",
    "owner": "maintainers", "reviewCondition": "Self-test fixture." },
  { "pluginId": "10038", "urlPattern": "^http://localhost:8080/Account/Login$", "rationale": "Fixture only.",
    "owner": "maintainers", "reviewCondition": "Self-test fixture." } ] }
'@
    $covered = Get-ZapDastResult -ReportJson $gateReport -Origin $origin -FailOnRisk Medium -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $both
    Assert-True ($covered.GateViolations.Count -eq 0) 'An alert whose every instance is suppressed must pass the gate.'

    $wrongPlugin = Read-SuppressionFixture -SuppressionsJson '{ "suppressions": [ { "pluginId": "10020", "urlPattern": "^http://localhost:8080/Account/Login$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }'
    $otherRule = Get-ZapDastResult -ReportJson $gateReport -Origin $origin -FailOnRisk Medium -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $wrongPlugin
    Assert-True ($otherRule.GateViolations.Count -eq 1) 'A suppression for a different rule must not suppress the alert.'

    # Controlled regression (#194, rollout stage 4). The alerts, rule IDs, risks, and instance URLs of CI run
    # 46195358284, in which a throwaway branch switched ReferenceApplication:SecurityHeaders:Enabled off in the
    # Production-shaped host. The checked-in dispositions are applied for that environment, as in CI. The Medium gate
    # must fail on exactly the two Medium header alerts, while the same report without the header alerts, which is the
    # normal Production-shaped result (CI run 46194451611), must pass.
    $regressionReport = @'
{
  "@programName": "ZAP",
  "@version": "2.17.0",
  "site": [ { "@name": "http://localhost:8080", "alerts": [
    { "pluginid": "10038", "name": "Content Security Policy (CSP) Header Not Set", "riskcode": "2", "count": "5",
      "instances": [ { "uri": "http://localhost:8080/" }, { "uri": "http://localhost:8080/Account/Login" },
        { "uri": "http://localhost:8080/Account/Login?password=zap-passive-canary" },
        { "uri": "http://localhost:8080/Account/Login?returnUrl=https%3A%2F%2Fexample.invalid%2F" },
        { "uri": "http://localhost:8080/Home/Error/500" } ] },
    { "pluginid": "10020", "name": "Missing Anti-clickjacking Header", "riskcode": "2", "count": "4",
      "instances": [ { "uri": "http://localhost:8080/" }, { "uri": "http://localhost:8080/Account/Login" },
        { "uri": "http://localhost:8080/Account/Login?ReturnUrl=%2Frobots.txt" },
        { "uri": "http://localhost:8080/Account/Login?password=zap-passive-canary" } ] },
    { "pluginid": "10021", "name": "X-Content-Type-Options Header Missing", "riskcode": "1", "count": "4",
      "instances": [ { "uri": "http://localhost:8080/Account/Login?password=zap-passive-canary" },
        { "uri": "http://localhost:8080/health" }, { "uri": "http://localhost:8080/health/audit-integrity" },
        { "uri": "http://localhost:8080/health/live" } ] },
    { "pluginid": "10024", "name": "Information Disclosure - Sensitive Information in URL", "riskcode": "0", "count": "1",
      "instances": [ { "uri": "http://localhost:8080/Account/Login?password=zap-passive-canary" } ] } ] } ]
}
'@
    $regressionCanaryUrl = 'http://localhost:8080/Account/Login?password=zap-passive-canary'
    $regressionEnvironment = 'production-unauthenticated'
    $regressionDispositionsPath = Join-Path -Path $PSScriptRoot -ChildPath '../.zap/alert-suppressions.json'
    $regressionDispositions = @()
    if (Test-Path -LiteralPath $regressionDispositionsPath -PathType Leaf) {
        try {
            $regressionDispositions = ConvertTo-ZapSuppressionList -Origin $origin -SuppressionsJson (Get-Content -LiteralPath $regressionDispositionsPath -Raw) -CanaryUrls @($regressionCanaryUrl)
        }
        catch {
            # The checked-in dispositions check at the end of the self-test reports an invalid file.
            $regressionDispositions = @()
        }
    }

    $regression = Get-ZapDastResult -ReportJson $regressionReport -Origin $origin -CanaryUrl $regressionCanaryUrl -FailOnRisk Medium -Environment $regressionEnvironment -Today $fixtureToday -Suppressions $regressionDispositions
    $regressionGate = @($regression.GateViolations | ForEach-Object { "$($_.Risk) $($_.PluginId) $($_.Unsuppressed)" } | Sort-Object)
    Assert-True ($regression.CanaryDetected -and $regression.ScopeViolations.Count -eq 0) 'The controlled regression must keep the canary detected and the scope guard passing.'
    Assert-True (($regressionGate -join ', ') -ceq 'Medium 10020 4, Medium 10038 5') "The controlled regression must fail the Medium gate on exactly 10020 (4) and 10038 (5) unsuppressed instances, found '$($regressionGate -join ', ')'."
    Assert-True ($regression.SuppressedCount -eq 0 -and $regression.UnsuppressedCount -eq 14) 'No checked-in disposition may suppress the controlled regression alerts.'
    $regressionMarkdown = ConvertTo-ZapDastMarkdown -Result $regression -Origin $origin
    Assert-True ($regressionMarkdown.Contains('| Medium | 10038 | Content Security Policy \(CSP\) Header Not Set | 5 | 0 | 5 | 0 |') -and $regressionMarkdown.Contains('| Medium | 10020 | Missing Anti\-clickjacking Header | 4 | 0 | 4 | 0 |')) 'The controlled regression summary must list both Medium alerts as unsuppressed.'
    $regressionReportOnly = Get-ZapDastResult -ReportJson $regressionReport -Origin $origin -CanaryUrl $regressionCanaryUrl -Environment $regressionEnvironment -Today $fixtureToday -Suppressions $regressionDispositions
    Assert-True ($regressionReportOnly.GateViolations.Count -eq 0) 'The controlled regression must stay report-only without -FailOnRisk.'
    $regressionLowGate = Get-ZapDastResult -ReportJson $regressionReport -Origin $origin -CanaryUrl $regressionCanaryUrl -FailOnRisk Low -Environment $regressionEnvironment -Today $fixtureToday -Suppressions $regressionDispositions
    Assert-True (@($regressionLowGate.GateViolations).Count -eq 3) 'A Low gate must also catch the controlled regression Low alert 10021.'

    $baselineReport = $regressionReport -replace '(?s)    \{ "pluginid": "10038".*?(    \{ "pluginid": "10024")', '$1'
    Assert-True ($baselineReport -ne $regressionReport -and -not $baselineReport.Contains('"10020"')) 'The baseline fixture must remove the header alerts.'
    $baseline = Get-ZapDastResult -ReportJson $baselineReport -Origin $origin -CanaryUrl $regressionCanaryUrl -FailOnRisk Medium -Environment $regressionEnvironment -Today $fixtureToday -Suppressions $regressionDispositions
    Assert-True ($baseline.CanaryDetected -and $baseline.GateViolations.Count -eq 0 -and $baseline.InstanceCount -eq 1) 'The normal Production-shaped result (only the canary) must pass the Medium gate.'

    $noInstances = Get-ZapDastResult -ReportJson '{ "site": [ { "@name": "http://localhost:8080", "alerts": [ { "pluginid": "40012", "name": "x", "riskcode": "3", "count": "1" } ] } ] }' -Origin $origin -FailOnRisk Medium -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $both
    Assert-True ($noInstances.GateViolations.Count -eq 1) 'An alert without listed instances must not be treated as suppressed.'

    $truncated = Get-ZapDastResult -ReportJson ($gateReport -replace '"riskcode": "2", "count": "2"', '"riskcode": "2", "count": "3"') -Origin $origin -FailOnRisk Medium -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $both
    Assert-True ($truncated.GateViolations.Count -eq 1 -and $truncated.GateViolations[0].Unsuppressed -eq 1) 'Instances counted but not listed must be treated as unsuppressed even when every listed instance is suppressed.'

    $queryScoped = Read-SuppressionFixture -SuppressionsJson '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/Account/Login\\?ReturnUrl=.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }'
    Assert-True (@($queryScoped).Count -eq 1) 'A literal path with a regular-expression query part must be accepted.'
    Assert-True ($queryScoped[0].Regex.IsMatch('http://localhost:8080/Account/Login?ReturnUrl=%2Frobots.txt')) 'A query-scoped suppression must match its path with any query value.'
    Assert-True (-not $queryScoped[0].Regex.IsMatch('http://localhost:8080/Account/LoginX?ReturnUrl=1')) 'A query-scoped suppression must not match a different path.'

    $emptyList = Read-SuppressionFixture -SuppressionsJson '{ "suppressions": [] }'
    Assert-True (@($emptyList).Count -eq 0) 'An empty suppressions array must load as an empty list.'

    $invalidSuppressions = @(
        'not json',
        '{ }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x$", "rationale": "r", "owner": "o" } ] }',
        '{ "suppressions": [ { "pluginId": "abc", "urlPattern": "^http://localhost:8080/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "http://localhost:8080/x", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^.*/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x(y$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        # Null or non-object entries.
        '{ "suppressions": [ null ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" }, null ] }',
        '{ "suppressions": [ "^http://localhost:8080/x$" ] }',
        '{ "suppressions": null }',
        # The suppressions value must be an array, and it must be the only top-level field. These entries are otherwise
        # valid once completed, so only the container shape makes them invalid.
        '{ "suppressions": { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } }',
        '{ "suppressions": "^http://localhost:8080/x$" }',
        '{ "suppressions": 1 }',
        '[ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ]',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ], "globalSuppressions": [] }',
        # Catch-alls rooted at the authorized origin, and patterns for any other origin.
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/(.*)$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/[^?]*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/\\w+$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/Z?.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/n.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^https?://localhost:8080/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://example.com/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        # Prefix catch-alls and other non-literal paths that dodge the fixed probes.
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/a.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/Account.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/Account/[A-Za-z]+$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/Account/Login|css/x$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/css/x.css$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x\\$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x\\?y|^http://localhost:8080/A.*$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }',
        '{ "suppressions": [ { "pluginId": "10038", "urlPattern": "^http://localhost:8080/x\\?(y|z)$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }'
    )
    foreach ($invalid in $invalidSuppressions) {
        $threw = $false
        try {
            [void](Read-SuppressionFixture -SuppressionsJson $invalid)
        }
        catch {
            $threw = $true
        }

        Assert-True $threw "Invalid suppressions must throw: $invalid"
    }

    # Baseline dispositions: required environment, disposition and review-by date. These fixtures are written in full.
    $complete = '"pluginId": "10112", "urlPattern": "^http://localhost:8080/governance-explorer$", "rationale": "r", "summaryRationale": "local-redirect-scanner-limitation", "owner": "o", "reviewCondition": "c", "summaryReviewTrigger": "local-redirect-handling-changes"'
    $invalidDispositions = @(
        "{ `"suppressions`": [ { $complete, `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"production`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"Development-Authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"accepted`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"next year`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-02-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"30/06/2027`" } ] }",
        # Values are never coerced: every field must be a JSON string, and unknown fields are rejected.
        "{ `"suppressions`": [ { $($complete -replace '"pluginId": "10112"', '"pluginId": 10112'), `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $($complete -replace '"owner": "o"', '"owner": 123'), `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $($complete -replace '"rationale": "r"', '"rationale": [ "r" ]'), `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`", `"scope`": `"global`" } ] }",
        "{ `"suppressions`": [ { $($complete -replace '"summaryRationale": "local-redirect-scanner-limitation"', '"summaryRationale": "free-form"'), `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }",
        "{ `"suppressions`": [ { $($complete -replace '"summaryReviewTrigger": "local-redirect-handling-changes"', '"summaryReviewTrigger": "free-form"'), `"environment`": `"development-authenticated`", `"disposition`": `"scanner-limitation`", `"reviewBy`": `"2027-06-30`" } ] }"
    )
    Assert-True ($invalidDispositions[9].Contains('"pluginId": 10112') -and $invalidDispositions[10].Contains('"owner": 123') -and $invalidDispositions[11].Contains('"rationale": [ "r" ]')) 'The type fixtures must replace the string values they test.'
    foreach ($invalid in $invalidDispositions) {
        $threw = $false
        try {
            [void](ConvertTo-ZapSuppressionList -Origin $origin -SuppressionsJson $invalid)
        }
        catch {
            $threw = $true
        }

        Assert-True $threw "Invalid disposition must throw: $invalid"
    }

    $validDisposition = ConvertTo-ZapSuppressionList -Origin $origin -SuppressionsJson "{ `"suppressions`": [ { $complete, `"environment`": `"development-authenticated`", `"disposition`": `"acceptable-platform-behavior`", `"reviewBy`": `"2027-06-30`" } ] }"
    Assert-True (@($validDisposition).Count -eq 1 -and $validDisposition[0].ReviewBy -eq [datetime]::new(2027, 6, 30)) 'A complete disposition must load with its review-by date.'

    # The canary can never be suppressed: no pattern may match a canary URL, for any rule.
    $canaryPatterns = @(
        @{ Rule = '10024'; Pattern = '^http://localhost:8080/Account/Login\\?password=zap-passive-canary$' },
        @{ Rule = '10024'; Pattern = '^http://localhost:8080/Account/Login\\?.*$' },
        @{ Rule = '10024'; Pattern = '^http://localhost:8080/governance-explorer\\?password=.+$' },
        @{ Rule = '10112'; Pattern = '^http://localhost:8080/governance-explorer\\?password=zap-passive-canary$' },
        @{ Rule = '10112'; Pattern = '^http://localhost:8080/governance-explorer\\?.*canary.*$' }
    )
    foreach ($canaryPattern in $canaryPatterns) {
        $threw = $false
        try {
            [void](Read-SuppressionFixture -SuppressionsJson "{ `"suppressions`": [ { `"pluginId`": `"$($canaryPattern.Rule)`", `"urlPattern`": `"$($canaryPattern.Pattern)`", `"rationale`": `"r`", `"owner`": `"o`", `"reviewCondition`": `"c`" } ] }")
        }
        catch {
            $threw = $_.Exception.Message.Contains('canary')
        }

        Assert-True $threw "A suppression matching a canary URL must be rejected: rule $($canaryPattern.Rule) $($canaryPattern.Pattern)"
    }

    $customCanaryRejected = $false
    try {
        [void](ConvertTo-ZapSuppressionList -Origin $origin -CanaryUrls @('http://localhost:8080/health?password=zap-passive-canary') -SuppressionsJson "{ `"suppressions`": [ { `"pluginId`": `"10024`", `"environment`": `"development-authenticated`", `"urlPattern`": `"^http://localhost:8080/health\\?.*$`", `"disposition`": `"scanner-limitation`", `"rationale`": `"r`", `"summaryRationale`": `"local-redirect-scanner-limitation`", `"owner`": `"o`", `"reviewBy`": `"2027-06-30`", `"reviewCondition`": `"c`", `"summaryReviewTrigger`": `"local-redirect-handling-changes`" } ] }")
    }
    catch {
        $customCanaryRejected = $_.Exception.Message.Contains('canary')
    }
    Assert-True $customCanaryRejected 'A suppression matching the -CanaryUrl of the run must be rejected.'

    # Development-shaped report: the canary, the canary query copied into spidered form URLs, and session cookies.
    $devCanaryUrl = 'http://localhost:8080/governance-explorer?password=zap-passive-canary'
    $devReport = @'
{
  "site": [ { "@name": "http://localhost:8080", "alerts": [
    { "pluginid": "10024", "name": "Information Disclosure - Sensitive Information in URL", "riskcode": "0", "count": "2",
      "instances": [ { "uri": "http://localhost:8080/governance-explorer?decisionReceiptId=ZAP&password=zap-passive-canary" },
                     { "uri": "http://localhost:8080/governance-explorer?password=zap-passive-canary" } ] },
    { "pluginid": "10112", "name": "Session Management Response Identified", "riskcode": "0", "count": "3",
      "instances": [ { "uri": "http://localhost:8080/governance-explorer" }, { "uri": "http://localhost:8080/Account/Login" },
                     { "uri": "http://localhost:8080/governance-explorer?password=zap-passive-canary" } ] } ] } ]
}
'@
    $devDispositions = Read-SuppressionFixture -SuppressionsJson @'
{ "suppressions": [
  { "pluginId": "10024", "urlPattern": "^http://localhost:8080/governance-explorer\\?.+&password=zap-passive-canary(?:&.*)?$",
    "rationale": "r", "owner": "o", "reviewCondition": "c" },
  { "pluginId": "10112", "urlPattern": "^http://localhost:8080/governance-explorer$", "rationale": "r", "owner": "o", "reviewCondition": "c" },
  { "pluginId": "10112", "urlPattern": "^http://localhost:8080/Account/Login$", "rationale": "r", "owner": "o", "reviewCondition": "c" } ] }
'@
    $dev = Get-ZapDastResult -ReportJson $devReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $devDispositions
    Assert-True $dev.CanaryDetected 'Dispositions must not hide the canary.'
    Assert-True ($dev.InstanceCount -eq 5 -and $dev.SuppressedCount -eq 3 -and $dev.UnsuppressedCount -eq 2) "Development fixture must count 5 instances, 3 suppressed and 2 unsuppressed (found $($dev.InstanceCount), $($dev.SuppressedCount), $($dev.UnsuppressedCount))."
    Assert-True (@($dev.UnusedSuppressions).Count -eq 0) 'Every Development fixture disposition must be used.'
    $devMarkdown = ConvertTo-ZapDastMarkdown -Result $dev -Origin $origin
    Assert-True ($devMarkdown.Contains('- Alert instances: 5 total, 3 suppressed, 2 unsuppressed')) 'The summary must report suppressed and unsuppressed instance totals.'
    Assert-True ($devMarkdown.Contains('| Informational | 5 | 3 | 2 |')) 'The risk table must report detected, suppressed, and unsuppressed instances per risk.'
    Assert-True ($devMarkdown.Contains('- Baseline dispositions (`development-authenticated`): 3 in force, 0 unused, 0 past review-by date')) 'The summary must name the environment and disposition counts.'

    # Defense in depth: even a suppression object that bypassed the loader never suppresses an instance on the canary URL.
    $bypass = @([pscustomobject]@{
            Index = 0; PluginId = '10024'; Environment = $fixtureEnvironment; UrlPattern = '^bypass$'; Owner = 'o'
            Regex = [System.Text.RegularExpressions.Regex]::new('^http://localhost:8080/governance-explorer.*$'); ReviewBy = [datetime]::new(2027, 6, 30)
        })
    $bypassed = Get-ZapDastResult -ReportJson $devReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today $fixtureToday -Suppressions $bypass -FailOnRisk Low
    Assert-True ($bypassed.CanaryDetected -and @($bypassed.Alerts | Where-Object { $_.PluginId -eq '10024' })[0].Unsuppressed -eq 1) 'An instance on the canary URL must never be suppressed.'

    # Environment scoping: dispositions for the other scan never apply.
    $otherEnvironment = Get-ZapDastResult -ReportJson $devReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment 'production-unauthenticated' -Today $fixtureToday -Suppressions $devDispositions
    Assert-True ($otherEnvironment.SuppressedCount -eq 0 -and $otherEnvironment.SuppressionCount -eq 0 -and @($otherEnvironment.UnusedSuppressions).Count -eq 0) 'Dispositions for another environment must neither apply nor be reported as unused.'

    $environmentRequired = $false
    try {
        [void](Get-ZapDastResult -ReportJson $devReport -Origin $origin -Suppressions $devDispositions)
    }
    catch {
        $environmentRequired = $true
    }
    Assert-True $environmentRequired 'Applying dispositions without -Environment must throw.'

    # Review-by dates: an entry is applied through its review-by date and not after it.
    $onReviewDate = Get-ZapDastResult -ReportJson $devReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today ([datetime]::new(2027, 6, 30)) -Suppressions $devDispositions
    Assert-True ($onReviewDate.SuppressedCount -eq 3 -and @($onReviewDate.ExpiredSuppressions).Count -eq 0) 'A disposition must still apply on its review-by date.'
    $expired = Get-ZapDastResult -ReportJson $devReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today ([datetime]::new(2027, 7, 1)) -Suppressions $devDispositions
    Assert-True ($expired.SuppressedCount -eq 0 -and $expired.UnsuppressedCount -eq 5 -and @($expired.ExpiredSuppressions).Count -eq 3 -and $expired.SuppressionCount -eq 0) 'A disposition past its review-by date must no longer suppress anything.'

    $conditional = ConvertTo-ZapSuppressionList -Origin $origin -CanaryUrls @($devCanaryUrl) -SuppressionsJson @'
{ "suppressions": [ { "pluginId": "6", "environment": "development-authenticated", "urlPattern": "^http://localhost:8080/Account/Login\\?returnUrl=%2FLogin$", "disposition": "scanner-limitation", "parameter": "returnUrl", "confidence": "Low", "evidenceCondition": "empty", "rationale": "credential=summary-secret cookie=summary-cookie payload=summary-payload", "summaryRationale": "local-redirect-scanner-limitation", "owner": "@cdcavell", "reviewBy": "2027-06-30", "reviewCondition": "response=summary-response query=summary-query", "summaryReviewTrigger": "local-redirect-handling-changes" } ] }
'@
    $conditionalReport = @'
{ "site": [ { "@name": "http://localhost:8080", "alerts": [
  { "pluginid": "6", "name": "Path Traversal", "riskcode": "3", "confidence": "1", "count": "1", "instances": [ { "uri": "http://localhost:8080/Account/Login?returnUrl=%2FLogin", "param": "returnUrl", "evidence": "" } ] },
  { "pluginid": "10024", "name": "Information Disclosure", "riskcode": "0", "count": "1", "instances": [ { "uri": "http://localhost:8080/governance-explorer?password=zap-passive-canary" } ] }
] } ] }
'@
    $conditionalResult = Get-ZapDastResult -ReportJson $conditionalReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today $fixtureToday -FailOnRisk Medium -Suppressions $conditional
    $conditionalMarkdown = ConvertTo-ZapDastMarkdown -Result $conditionalResult -Origin $origin
    Assert-True ($conditionalResult.Passed -and $conditionalResult.Counts.High.Detected -eq 1 -and $conditionalResult.Counts.High.Suppressed -eq 1 -and $conditionalResult.Counts.High.Unsuppressed -eq 0) 'The conditional High example must pass as 1/1/0.'
    Assert-True ($conditionalMarkdown.Contains('category scanner\-limitation') -and -not $conditionalMarkdown.Contains('%2FLogin')) 'Applied disposition output must show the category and redact query values.'
    Assert-True (-not $conditionalMarkdown.Contains('summary-secret') -and -not $conditionalMarkdown.Contains('summary-cookie') -and -not $conditionalMarkdown.Contains('summary-payload') -and -not $conditionalMarkdown.Contains('summary-response') -and -not $conditionalMarkdown.Contains('summary-query') -and $conditionalMarkdown.Contains('scanner varied a local\-redirect parameter')) 'Free-form rationale and review-condition values must never enter the CI summary; only allowlisted script-owned text may render.'
    foreach ($change in @(
            @{ From = '"param": "returnUrl"'; To = '"param": "other"' },
            @{ From = '"confidence": "1"'; To = '"confidence": "2"' },
            @{ From = '"confidence": "1"'; To = '"confidence": "9"' },
            @{ From = '"evidence": ""'; To = '"evidence": "changed"' },
            @{ From = '"evidence": ""'; To = '"other": ""' }
        )) {
        $changed = Get-ZapDastResult -ReportJson $conditionalReport.Replace($change.From, $change.To) -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today $fixtureToday -FailOnRisk Medium -Suppressions $conditional
        Assert-True (-not $changed.Passed -and $changed.UnsuppressedAtThreshold -eq 1) 'Changed or unverifiable scanner conditions must fail closed.'
    }

    $secondHighReport = $conditionalReport.Replace('"count": "1", "instances": [ { "uri": "http://localhost:8080/Account/Login?returnUrl=%2FLogin", "param": "returnUrl", "evidence": "" } ]', '"count": "2", "instances": [ { "uri": "http://localhost:8080/Account/Login?returnUrl=%2FLogin", "param": "returnUrl", "evidence": "" }, { "uri": "http://localhost:8080/Account/Login?other=%2FLogin", "param": "other", "evidence": "" } ]')
    $secondHigh = Get-ZapDastResult -ReportJson $secondHighReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -Today $fixtureToday -FailOnRisk Medium -Suppressions $conditional
    Assert-True (-not $secondHigh.Passed -and $secondHigh.Counts.High.Detected -eq 2 -and $secondHigh.Counts.High.Suppressed -eq 1 -and $secondHigh.Counts.High.Unsuppressed -eq 1) 'A second unmatched High must fail as 2/1/1.'

    $productionIsolation = Get-ZapDastResult -ReportJson $devReport -Origin $origin -CanaryUrl $devCanaryUrl -Environment 'production-unauthenticated' -Today $fixtureToday -Suppressions $devDispositions
    Assert-True ($productionIsolation.SuppressionCount -eq 0 -and $productionIsolation.SuppressedCount -eq 0) 'Development governance-explorer dispositions must never suppress Production findings.'

    $noAlerts = Get-ZapDastResult -ReportJson '{ "site": [ { "@name": "http://localhost:8080", "alerts": [] } ] }' -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -FailOnRisk Medium
    $noAlertsMarkdown = ConvertTo-ZapDastMarkdown -Result $noAlerts -Origin $origin
    Assert-True (-not $noAlerts.Passed -and $noAlertsMarkdown.Contains('| High | 0 | 0 | 0 |') -and $noAlertsMarkdown.Contains('Scanner check: **MISSING**')) 'A no-alert report must show zero rows and fail the missing scanner prerequisite.'

    $redacted = Get-ZapDastResult -ReportJson $conditionalReport -UrlList @('https://user:secret@example.invalid/private/path?token=private-value') -Origin $origin -CanaryUrl $devCanaryUrl -Environment $fixtureEnvironment -FailOnRisk Medium -Suppressions $conditional -Today $fixtureToday
    $redactedMarkdown = ConvertTo-ZapDastMarkdown -Result $redacted -Origin $origin
    Assert-True (-not $redacted.Passed -and -not $redactedMarkdown.Contains('secret') -and -not $redactedMarkdown.Contains('private-value') -and $redactedMarkdown.Contains('redacted')) 'Scope output must redact credentials and query values.'
    Assert-True ((ConvertTo-ZapDastMarkdown -Result $expired -Origin $origin).Contains('past their review-by date')) 'The summary must list dispositions past their review-by date.'

    # The checked-in baseline must load: every entry complete, narrow, and clear of both canary URLs.
    $liveDispositionsPath = Join-Path -Path $PSScriptRoot -ChildPath '../.zap/alert-suppressions.json'
    if (Test-Path -LiteralPath $liveDispositionsPath -PathType Leaf) {
        try {
            [void](ConvertTo-ZapSuppressionList -Origin $origin -SuppressionsJson (Get-Content -LiteralPath $liveDispositionsPath -Raw))
        }
        catch {
            $failures.Add("The checked-in .zap/alert-suppressions.json is invalid: $($_.Exception.Message)")
        }
    }
    else {
        $failures.Add('The checked-in .zap/alert-suppressions.json was not found.')
    }

    $processRoot = Join-Path ([IO.Path]::GetTempPath()) "reference-zap-summary-$([guid]::NewGuid().ToString('N'))"
    try {
        $null = New-Item -ItemType Directory -Path $processRoot
        $reportFile = Join-Path $processRoot 'report.json'
        $urlsFile = Join-Path $processRoot 'urls.txt'
        $dispositionsFile = Join-Path $processRoot 'dispositions.json'
        Set-Content -LiteralPath $reportFile -Value $conditionalReport
        Set-Content -LiteralPath $urlsFile -Value @($origin, $devCanaryUrl)
        Set-Content -LiteralPath $dispositionsFile -Value @'
{ "suppressions": [ { "pluginId": "6", "environment": "development-authenticated", "urlPattern": "^http://localhost:8080/Account/Login\\?returnUrl=%2FLogin$", "disposition": "scanner-limitation", "parameter": "returnUrl", "confidence": "Low", "evidenceCondition": "empty", "rationale": "fixture", "summaryRationale": "local-redirect-scanner-limitation", "owner": "@cdcavell", "reviewBy": "2099-01-01", "reviewCondition": "fixture", "summaryReviewTrigger": "local-redirect-handling-changes" } ] }
'@
        & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -ReportPath $reportFile -UrlListPath $urlsFile -CanaryUrl $devCanaryUrl -SuppressionsPath $dispositionsFile -Environment $fixtureEnvironment -FailOnRisk Medium *> $null
        Assert-True ($LASTEXITCODE -eq 0) 'The process must exit zero for a passing evaluated result.'
        Set-Content -LiteralPath $reportFile -Value $conditionalReport.Replace('"evidence": ""', '"evidence": "changed"')
        & pwsh -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -ReportPath $reportFile -UrlListPath $urlsFile -CanaryUrl $devCanaryUrl -SuppressionsPath $dispositionsFile -Environment $fixtureEnvironment -FailOnRisk Medium *> $null
        Assert-True ($LASTEXITCODE -ne 0) 'The process must return non-zero for a failing evaluated result.'
    }
    finally {
        if (Test-Path -LiteralPath $processRoot) { Remove-Item -LiteralPath $processRoot -Recurse -Force }
    }
    $global:LASTEXITCODE = 0

    if ($failures.Count -gt 0) {
        $failures | ForEach-Object { Write-Error -Message $_ -ErrorAction Continue }
        throw "Write-ZapDastSummary self-test failed with $($failures.Count) failure(s)."
    }

    Write-Host 'Write-ZapDastSummary self-test passed.'
}

if ($SelfTest) {
    Invoke-SelfTest
    return
}

if ([string]::IsNullOrWhiteSpace($ReportPath) -or -not (Test-Path -LiteralPath $ReportPath -PathType Leaf)) {
    throw "ZAP JSON report was not found: '$ReportPath'."
}

if ([string]::IsNullOrWhiteSpace($UrlListPath) -or -not (Test-Path -LiteralPath $UrlListPath -PathType Leaf)) {
    throw "ZAP URL export was not found: '$UrlListPath'."
}

$suppressions = @()
if (-not [string]::IsNullOrWhiteSpace($SuppressionsPath)) {
    if (-not (Test-Path -LiteralPath $SuppressionsPath -PathType Leaf)) {
        throw "Alert suppressions file was not found: '$SuppressionsPath'."
    }

    if ([string]::IsNullOrWhiteSpace($Environment)) {
        throw '-Environment is required with -SuppressionsPath, because each disposition applies to one scan environment.'
    }

    $suppressions = ConvertTo-ZapSuppressionList `
        -Origin $AllowedOrigin `
        -SuppressionsJson (Get-Content -LiteralPath $SuppressionsPath -Raw) `
        -CanaryUrls @($CanaryUrl)
}

$result = Get-ZapDastResult `
    -ReportJson (Get-Content -LiteralPath $ReportPath -Raw) `
    -UrlList @(Get-Content -LiteralPath $UrlListPath) `
    -Origin $AllowedOrigin `
    -CanaryUrl $CanaryUrl `
    -CanaryPluginId $CanaryPluginId `
    -FailOnRisk $FailOnRisk `
    -Suppressions $suppressions `
    -Environment $Environment

$summary = ConvertTo-ZapDastMarkdown -Result $result -Origin $AllowedOrigin
Write-Host $summary

if (-not [string]::IsNullOrWhiteSpace($SummaryPath)) {
    Add-Content -LiteralPath $SummaryPath -Value $summary -Encoding utf8
}

if (-not $result.Passed) {
    if ($result.ScopeViolations.Count -gt 0) {
        throw "ZAP requested $($result.ScopeViolations.Count) URL(s) outside the authorized origin '$AllowedOrigin'."
    }
    if (-not [string]::IsNullOrWhiteSpace($CanaryUrl) -and -not $result.CanaryDetected) {
        throw "Passive-scan canary was not detected: rule $CanaryPluginId raised no alert on '$CanaryUrl'. The passive scanner may not have analyzed the traffic, so this report cannot be treated as clean."
    }
    if ($result.GateViolations.Count -gt 0) {
        $names = ($result.GateViolations | ForEach-Object { "$($_.Risk) $($_.PluginId)" }) -join ', '
        throw "ZAP reported $($result.GateViolations.Count) unsuppressed alert type(s) at $FailOnRisk or higher: $names. Fix the application, or record a narrow, reviewed disposition in .zap/alert-suppressions.json."
    }
    throw 'ZAP DAST evaluation failed.'
}
