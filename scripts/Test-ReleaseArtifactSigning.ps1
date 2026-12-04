[CmdletBinding()]
param(
    [Parameter()]
    [string] $RepositoryRoot = (Split-Path -Parent $PSScriptRoot),

    [Parameter()]
    [string] $Tag,

    [Parameter()]
    [string] $Repository = 'AsiBackbone/ReferenceApplication',

    [Parameter()]
    [AllowEmptyCollection()]
    [string[]] $AssetName,

    [Parameter()]
    [switch] $SelfTest
)

# Enforces the release-artifact signing decision recorded in docs/release-artifact-signing.md (#129, #203).
#
# While the decision is "Not Applicable — Current Distribution Model", a published release must carry no attached
# assets: GitHub's auto-generated source archives are the only distributables, and they are not uploaded assets. If a
# release gains an attached asset, the classification no longer describes reality and this check fails until the
# decision is revisited and signing is implemented. Any other decision value, including the retired "Deferred", fails
# closed. The em dash is built from its code point so the comparison does not depend on how this file's encoding is
# read.
#
# Asset names come from -AssetName when supplied, otherwise from `gh release view <Tag>`. Any failure to read the
# decision or the release fails the check; nothing is treated as "no assets" by default.
#
# Run with -SelfTest to exercise the decision parsing and every pass/fail path without network access.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$decisionRelativePath = 'docs/release-artifact-signing.md'
$notApplicableDecision = "Not Applicable $([char]0x2014) Current Distribution Model"

function Get-SigningDecision([string] $DecisionText) {
    $match = [regex]::Match($DecisionText, '(?m)^\*\*Decision:\*\*[ \t]*(?<decision>[^\r\n]*?)[ \t]*\r?$')
    if (-not $match.Success) {
        throw "Release artifact signing check failed: $decisionRelativePath does not record a '**Decision:**' line."
    }

    return $match.Groups['decision'].Value
}

function Assert-ReleaseAssetsMatchDecision([string] $Decision, [string] $ReleaseTag, [string[]] $Assets) {
    $attached = @($Assets | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

    if ($Decision -cne $notApplicableDecision) {
        throw ("Release artifact signing check failed: decision '$Decision' is not supported by this validator. " +
            'Implementing signing must extend this check to verify each asset''s Sigstore bundle and signer ' +
            'identity before the decision can change.')
    }

    if ($attached.Count -gt 0) {
        throw ("Release artifact signing check failed: release '$ReleaseTag' has attached asset(s) " +
            "[$($attached -join ', ')], but $decisionRelativePath classifies signing as not applicable because no " +
            'release assets are distributed. Revisit the decision and sign the exact published bytes before ' +
            'publishing release assets.')
    }

    return "Release '$ReleaseTag' has no attached assets; the not-applicable signing classification still holds."
}

function Get-PublishedAssetNames([string] $ReleaseTag, [string] $ReleaseRepository) {
    $names = & gh release view $ReleaseTag --repo $ReleaseRepository --json assets --jq '.assets[].name'
    if ($LASTEXITCODE -ne 0) {
        throw "Release artifact signing check failed: unable to read release '$ReleaseTag' from '$ReleaseRepository'."
    }

    return @($names)
}

function Invoke-SelfTest {
    $script:assertions = 0

    function Assert-Passes([string] $Name, [scriptblock] $Action) {
        try {
            $null = & $Action
        }
        catch {
            throw "Self-test '$Name' failed unexpectedly: $($_.Exception.Message)"
        }

        $script:assertions++
    }

    function Assert-Fails([string] $Name, [string] $ExpectedFragment, [scriptblock] $Action) {
        try {
            $null = & $Action
        }
        catch {
            if (-not $_.Exception.Message.Contains($ExpectedFragment, [StringComparison]::Ordinal)) {
                throw "Self-test '$Name' failed with an unexpected message: $($_.Exception.Message)"
            }

            $script:assertions++
            return
        }

        throw "Self-test '$Name' passed but was expected to fail."
    }

    Assert-Passes 'checked-in decision parses as not applicable' {
        $text = Get-Content -LiteralPath (Join-Path $RepositoryRoot $decisionRelativePath) -Raw -Encoding utf8
        if ((Get-SigningDecision $text) -cne $notApplicableDecision) {
            throw "The checked-in decision is not '$notApplicableDecision'."
        }
    }
    Assert-Fails 'missing decision line' "does not record a '**Decision:**' line" {
        Get-SigningDecision "# Release artifact signing`n`nNo decision here.`n"
    }
    Assert-Passes 'decision line with trailing whitespace and CRLF parses' {
        if ((Get-SigningDecision "**Decision:** $notApplicableDecision `r`n") -cne $notApplicableDecision) {
            throw 'The decision did not parse.'
        }
    }
    Assert-Passes 'not applicable with no assets' {
        Assert-ReleaseAssetsMatchDecision $notApplicableDecision 'v1.0.4' @()
    }
    Assert-Passes 'not applicable with blank asset output' {
        Assert-ReleaseAssetsMatchDecision $notApplicableDecision 'v1.0.4' @('', ' ')
    }
    Assert-Fails 'not applicable with an attached archive' 'has attached asset(s) [ReferenceApplication-1.0.5.zip]' {
        Assert-ReleaseAssetsMatchDecision $notApplicableDecision 'v1.0.5' @('ReferenceApplication-1.0.5.zip')
    }
    Assert-Fails 'not applicable with an archive and its bundle' 'has attached asset(s)' {
        Assert-ReleaseAssetsMatchDecision $notApplicableDecision 'v1.0.5' @('app.zip', 'app.zip.sigstore.json')
    }
    Assert-Fails 'retired Deferred decision fails closed' "decision 'Deferred' is not supported" {
        Assert-ReleaseAssetsMatchDecision 'Deferred' 'v1.0.5' @()
    }
    Assert-Fails 'decision with a hyphen instead of the em dash fails closed' 'is not supported' {
        Assert-ReleaseAssetsMatchDecision 'Not Applicable - Current Distribution Model' 'v1.0.5' @()
    }
    Assert-Fails 'unsupported decision fails closed' "decision 'Implemented' is not supported" {
        Assert-ReleaseAssetsMatchDecision 'Implemented' 'v1.0.5' @('app.zip', 'app.zip.sigstore.json')
    }

    Write-Host "Release artifact signing self-test passed ($script:assertions assertions)."
}

$RepositoryRoot = (Resolve-Path $RepositoryRoot).Path

if ($SelfTest) {
    Invoke-SelfTest
    return
}

if ([string]::IsNullOrWhiteSpace($Tag)) {
    throw 'Release artifact signing check failed: -Tag vMAJOR.MINOR.PATCH is required unless -SelfTest is specified.'
}

$decisionPath = Join-Path $RepositoryRoot $decisionRelativePath
if (-not (Test-Path -LiteralPath $decisionPath -PathType Leaf)) {
    throw "Release artifact signing check failed: required file is missing: $decisionPath"
}

$decision = Get-SigningDecision (Get-Content -LiteralPath $decisionPath -Raw -Encoding utf8)
$assets = if ($PSBoundParameters.ContainsKey('AssetName')) { @($AssetName) } else { Get-PublishedAssetNames $Tag $Repository }

Write-Host (Assert-ReleaseAssetsMatchDecision $decision $Tag $assets)
