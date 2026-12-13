using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using ReferenceApplication.Web.Tests.Infrastructure;

namespace ReferenceApplication.Web.Tests;

/// <summary>
/// Verifies that the versioned <c>main</c> branch ruleset requires every check the CI workflow produces, so a new CI
/// job cannot be added without also blocking merges on its failure.
/// </summary>
public sealed partial class RepositoryControlsTests
{
    private const string _ciWorkflowPath = ".github/workflows/ci.yml";
    private const string _mainRulesetPath = "eng/repository-controls/main-branch-ruleset.json";
    private const string _coverageFloorsPath = "eng/code-coverage-floors.json";
    private const string _linkWorkflowPath = ".github/workflows/link-validation.yml";
    private const string _versionWorkflowPath = ".github/workflows/version-consistency.yml";
    private const int _gitHubActionsIntegrationId = 15368;

    /// <summary>
    /// Verifies that each CI job name is a required status check on <c>main</c>.
    /// </summary>
    [Fact]
    public void MainRuleset_RequiresEveryCiJob()
    {
        string[] jobNames = [.. JobNameRegex()
            .Matches(RepositoryFiles.ReadAllText(_ciWorkflowPath))
            .Select(match => match.Groups["name"].Value.Trim())];
        HashSet<string> requiredChecks = [.. ReadRequiredChecks().Select(check => check.Context)];

        Assert.Contains("Container smoke test", jobNames);
        Assert.All(jobNames, jobName => Assert.True(
            requiredChecks.Contains(jobName),
            $"CI job '{jobName}' is not a required status check in {_mainRulesetPath}."));
    }

    /// <summary>
    /// Verifies that required checks are unique and bound to the GitHub Actions app, so another integration cannot
    /// satisfy them by posting a status with the same name.
    /// </summary>
    [Fact]
    public void MainRuleset_RequiredChecks_AreUniqueAndBoundToGitHubActions()
    {
        List<(string Context, int? IntegrationId)> checks = ReadRequiredChecks();

        Assert.NotEmpty(checks);
        Assert.Equal(checks.Count, checks.Select(check => check.Context).Distinct(StringComparer.Ordinal).Count());
        Assert.All(checks, check => Assert.Equal(_gitHubActionsIntegrationId, check.IntegrationId));
    }

    /// <summary>
    /// Verifies that the cross-repository alignment controls remain wired to pull requests and scheduled link review,
    /// that the deterministic version validator self-tests before checking the repository, and that ownership routes
    /// every path to the active maintainer without claiming independent approval.
    /// </summary>
    [Fact]
    public void AlignmentControls_AreWiredOwnedAndRequiredWhereApplicable()
    {
        string linkWorkflow = RepositoryFiles.ReadAllText(_linkWorkflowPath);
        string versionWorkflow = RepositoryFiles.ReadAllText(_versionWorkflowPath);
        string codeOwners = RepositoryFiles.ReadAllText(".github/CODEOWNERS");
        string lychee = RepositoryFiles.ReadAllText("lychee.toml");
        HashSet<string> requiredChecks = [.. ReadRequiredChecks().Select(check => check.Context)];

        Assert.Contains("pull_request:\n", linkWorkflow, StringComparison.Ordinal);
        Assert.Contains("schedule:\n", linkWorkflow, StringComparison.Ordinal);
        Assert.Contains("lycheeverse/lychee-action@e7477775783ea5526144ba13e8db5eec57747ce8", linkWorkflow, StringComparison.Ordinal);
        Assert.Contains("--offline", linkWorkflow, StringComparison.Ordinal);
        Assert.Contains("./docs/_site/**/*.html", linkWorkflow, StringComparison.Ordinal);
        Assert.Contains("security/advisories/new", lychee, StringComparison.Ordinal);

        int selfTest = versionWorkflow.IndexOf(
            "./scripts/Validate-VersionConsistency.ps1 -SelfTest",
            StringComparison.Ordinal);
        int validation = versionWorkflow.LastIndexOf(
            "./scripts/Validate-VersionConsistency.ps1",
            StringComparison.Ordinal);
        Assert.True(selfTest >= 0, "The version-consistency workflow does not self-test its validator.");
        Assert.True(validation > selfTest, "Repository version validation must run after the validator self-test.");
        Assert.Contains("Validate version consistency", requiredChecks);

        Assert.Contains("* @cdcavell", codeOwners, StringComparison.Ordinal);
        Assert.Contains("/src/ @cdcavell", codeOwners, StringComparison.Ordinal);
        Assert.Contains("/tests/ @cdcavell", codeOwners, StringComparison.Ordinal);
        Assert.Contains("/docs/ @cdcavell", codeOwners, StringComparison.Ordinal);
        Assert.Contains("/.github/ @cdcavell", codeOwners, StringComparison.Ordinal);
        Assert.Contains("/eng/repository-controls/ @cdcavell", codeOwners, StringComparison.Ordinal);
    }

    /// <summary>
    /// Verifies that the required build-and-test job collects coverage with the referenced coverlet.MTP extension,
    /// excludes generated migrations, self-tests and runs the coverage gate, and publishes the report even when the
    /// gate fails, so the package reference is never left unused and a coverage regression fails the job.
    /// </summary>
    [Fact]
    public void Ci_BuildAndTest_CollectsGatesAndPublishesCoverage()
    {
        string workflow = RepositoryFiles.ReadAllText(_ciWorkflowPath);
        string testProject = RepositoryFiles.ReadAllText(
            "tests/ReferenceApplication.Web.Tests/ReferenceApplication.Web.Tests.csproj");

        Assert.Contains("<PackageReference Include=\"coverlet.MTP\">", testProject, StringComparison.Ordinal);
        Assert.Contains("--coverlet\n", workflow, StringComparison.Ordinal);
        Assert.Contains("--coverlet-output-format cobertura", workflow, StringComparison.Ordinal);
        Assert.Contains("--coverlet-exclude-by-file \"**/Migrations/*.cs\"", workflow, StringComparison.Ordinal);
        Assert.Contains("--results-directory TestResults/coverage", workflow, StringComparison.Ordinal);
        Assert.Contains(
            "./scripts/Write-CoverageSummary.ps1 -ReportDirectory TestResults/coverage",
            workflow,
            StringComparison.Ordinal);
        Assert.Contains("./scripts/Write-CoverageSummary.ps1 -SelfTest", workflow, StringComparison.Ordinal);
        Assert.Contains("name: Summarize and gate coverage", workflow, StringComparison.Ordinal);
        Assert.Contains(
            "if: ${{ !cancelled() && steps.test-with-coverage.outcome == 'success' }}",
            workflow,
            StringComparison.Ordinal);
        Assert.Contains("name: coverage-report", workflow, StringComparison.Ordinal);
        Assert.Contains("if-no-files-found: error", workflow, StringComparison.Ordinal);
        Assert.True(File.Exists(RepositoryFiles.GetPath("scripts/Write-CoverageSummary.ps1")));
        Assert.True(File.Exists(RepositoryFiles.GetPath(_coverageFloorsPath)));

        Assert.DoesNotContain("not gated", workflow, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("without a threshold gate", RepositoryFiles.ReadAllText("README.md"), StringComparison.Ordinal);
    }

    /// <summary>
    /// Verifies that the coverage floors cover exactly the production projects under <c>src</c>, so neither production
    /// assembly can regress behind a well-covered one and a new production project cannot ship without a floor.
    /// </summary>
    [Fact]
    public void CoverageFloors_FloorEveryProductionAssemblyWithinBounds()
    {
        using var floors = JsonDocument.Parse(RepositoryFiles.ReadAllText(_coverageFloorsPath));
        JsonElement root = floors.RootElement;

        string[] expectedProductionAssemblies = ["ReferenceApplication.Infrastructure", "ReferenceApplication.Web"];
        string[] productionAssemblies = [.. Directory
            .EnumerateFiles(RepositoryFiles.GetPath("src"), "*.csproj", SearchOption.AllDirectories)
            .Select(projectPath => Path.GetFileNameWithoutExtension(projectPath.AsSpan()).ToString())
            .Order(StringComparer.Ordinal)];
        string[] flooredAssemblies = [.. root
            .GetProperty("assemblies")
            .EnumerateObject()
            .Select(assembly => assembly.Name)
            .Order(StringComparer.Ordinal)];

        Assert.Equal(expectedProductionAssemblies, productionAssemblies);
        Assert.Equal(productionAssemblies, flooredAssemblies);

        JsonElement tolerance = root.GetProperty("tolerance");
        Assert.InRange(tolerance.GetProperty("total").GetDecimal(), 0m, 2m);
        Assert.InRange(tolerance.GetProperty("assembly").GetDecimal(), 0m, 2m);

        AssertBaselinesInRange("total", root.GetProperty("total"));
        foreach (JsonProperty assembly in root.GetProperty("assemblies").EnumerateObject())
        {
            AssertBaselinesInRange(assembly.Name, assembly.Value);
        }
    }

    /// <summary>
    /// Verifies that the OWASP ZAP scan of the Production-shaped host (#194) stays bounded and loopback-only: the image
    /// is pinned by digest, the plan's context admits only the loopback origin and excludes the external sign-in,
    /// streaming, consequential and Development-only routes, the scan runs after readiness and before the posture
    /// assertions and teardown, the scope guard and canary run on every outcome, and reports are kept briefly.
    /// </summary>
    [Fact]
    public void Ci_ProductionDast_IsBoundedLoopbackOnlyAndReported()
    {
        string workflow = RepositoryFiles.ReadAllText(_ciWorkflowPath);
        string plan = RepositoryFiles.ReadAllText(".zap/reference-production-unauthenticated.yaml");

        Assert.Matches(ZapImageRegex(), workflow);
        Assert.Contains("./scripts/Write-ZapDastSummary.ps1 -SelfTest", workflow, StringComparison.Ordinal);
        Assert.True(File.Exists(RepositoryFiles.GetPath("scripts/Write-ZapDastSummary.ps1")));

        int ready = workflow.IndexOf("name: Migrate and serve in Production", StringComparison.Ordinal);
        int challenged = workflow.IndexOf("name: Verify anonymous requests are challenged locally", StringComparison.Ordinal);
        int scan = workflow.IndexOf("name: Run OWASP ZAP DAST scan (Production-shaped, unauthenticated)", StringComparison.Ordinal);
        int posture = workflow.IndexOf("name: Verify the Production posture", StringComparison.Ordinal);
        int teardown = workflow.IndexOf("name: Remove Production containers, volumes, and secrets", StringComparison.Ordinal);
        Assert.True(ready >= 0 && ready < challenged && challenged < scan && scan < posture && posture < teardown,
            "The Production DAST scan must run after readiness and the anonymous-challenge check, and before the posture assertions and teardown.");

        // GitHub Actions bounds: the job, the scan step (20-minute scan plus 30-second kill grace), and the separate
        // rate-limit wait.
        Assert.Equal("70", ReadTimeoutMinutes(workflow, "    name: Container smoke test\n"));
        Assert.Equal("21", ReadTimeoutMinutes(workflow, "      - name: Run OWASP ZAP DAST scan (Production-shaped, unauthenticated)\n"));
        Assert.Equal("2", ReadTimeoutMinutes(workflow, "      - name: Wait for the scan's rate-limit window to expire\n"));
        Assert.Contains("timeout --kill-after=30s 20m docker run", workflow, StringComparison.Ordinal);
        Assert.Contains("--network host", workflow, StringComparison.Ordinal);
        Assert.Contains("zap.sh -cmd -silent -host 127.0.0.1 -port 8090", workflow, StringComparison.Ordinal);
        Assert.Contains("-autorun /zap/plans/reference-production-unauthenticated.yaml", workflow, StringComparison.Ordinal);
        // The scan fails unless the active scan ran to completion with the whole allowlist, even though this plan only
        // warns on plan warnings.
        string productionScanStep = ReadStep(workflow, "Run OWASP ZAP DAST scan (Production-shaped, unauthenticated)");
        AssertActiveScanCompletionChecked(productionScanStep);
        Assert.Contains("if: always() && steps.zap-production.outcome != 'skipped'", workflow, StringComparison.Ordinal);
        Assert.Contains("-AllowedOrigin 'http://localhost:8080'", workflow, StringComparison.Ordinal);
        Assert.Contains("-CanaryUrl 'http://localhost:8080/Account/Login?password=zap-passive-canary'", workflow, StringComparison.Ordinal);
        Assert.Contains("name: dast-reference-production-unauthenticated", workflow, StringComparison.Ordinal);
        Assert.Contains("retention-days: 7", workflow, StringComparison.Ordinal);
        Assert.Contains("docker rm --force reference-zap-production", workflow, StringComparison.Ordinal);

        // The loopback origin is the only include path.
        Assert.Contains(
            "includePaths:\n        - \"^http://localhost:8080/.*$\"\n      excludePaths:\n",
            plan,
            StringComparison.Ordinal);
        // The exclusions are pinned as an exact set, so removing or adding one must update this test and the docs.
        string[] expectedExclusions =
        [
            "^http://localhost:8080/External/.*$",
            "^http://localhost:8080/signin-.*$",
            "^http://localhost:8080/signout-.*$",
            "^http://localhost:8080/Saml2.*$",
            "^http://localhost:8080/Account/Logout.*$",
            "^http://localhost:8080/api/v[^/]+/governance-evidence/notifications.*$",
            "^http://localhost:8080/api/v[^/]+/governed-operations/.+$",
            "^http://localhost:8080/api/v[^/]+/acknowledgments.*$",
            "^http://localhost:8080/api/v[^/]+/capability-tokens.*$",
            "^http://localhost:8080/Account/Demo.*$",
            "^http://localhost:8080/governance-explorer/reset-database.*$",
            "^http://localhost:8080/api/v[^/]+/governance-load-demonstration.*$",
            "^http://localhost:8080/api/v[^/]+/failure-scenarios.*$",
            "^http://localhost:8080/api/v[^/]+/decision-replay.*$",
            "^http://localhost:8080/api/v[^/]+/policy-simulator.*$",
            "^http://localhost:8080/api/v[^/]+/pipeline-inspector.*$",
        ];
        Assert.Equal(expectedExclusions.Order(StringComparer.Ordinal), ReadPlanExclusions(plan));

        // 60 requests per 60 seconds on this host: one request at a time, at most one every 1.1 seconds.
        AssertBoundedLoopbackOnlyGetPlan(plan, "reference-production-loopback", "1100");
    }

    /// <summary>
    /// Verifies that the OWASP ZAP scan of the signed-in Development host (#194, rollout stage 2) is fail-closed,
    /// bounded, loopback-only, and gated on unsuppressed Medium and High alerts: the workflow signs in once through the
    /// Development demo identity with the administrator role and without the consequential-execution capability, proves
    /// the session on the explorer
    /// and the anonymous challenge before ZAP starts, hands ZAP the masked cookie only through the environment, fails on
    /// any plan warning (so a failed authentication check never scans as anonymous), never uploads a report carrying the
    /// session, and removes the session and the Development host's volumes before the Production-shaped phase.
    /// </summary>
    [Fact]
    public void Ci_DevelopmentDast_IsAuthenticatedFailClosedLoopbackOnlyAndReported()
    {
        string workflow = RepositoryFiles.ReadAllText(_ciWorkflowPath);
        string plan = RepositoryFiles.ReadAllText(".zap/reference-development-authenticated.yaml");

        int serve = workflow.IndexOf("name: Serve the Development demonstration database", StringComparison.Ordinal);
        int signIn = workflow.IndexOf("name: Sign in with the Development demo identity", StringComparison.Ordinal);
        int scan = workflow.IndexOf("name: Run OWASP ZAP DAST scan (Development, authenticated)", StringComparison.Ordinal);
        int leakCheck = workflow.IndexOf("name: Check OWASP ZAP DAST reports for the session (Development, authenticated)", StringComparison.Ordinal);
        int summary = workflow.IndexOf("name: Summarize OWASP ZAP DAST results (Development, authenticated)", StringComparison.Ordinal);
        int upload = workflow.IndexOf("name: Upload OWASP ZAP DAST reports (Development, authenticated)", StringComparison.Ordinal);
        int cleanup = workflow.IndexOf("name: Remove OWASP ZAP container and Development session", StringComparison.Ordinal);
        int teardown = workflow.IndexOf("name: Remove containers and volumes", StringComparison.Ordinal);
        int production = workflow.IndexOf("name: Prepare test-only Production secrets", StringComparison.Ordinal);
        Assert.True(
            serve >= 0 && serve < signIn && signIn < scan && scan < leakCheck && leakCheck < summary && summary < upload &&
                upload < cleanup && cleanup < teardown && teardown < production,
            "The Development DAST scan must run after the demo host is served and the session is verified, and before the Development teardown and the Production-shaped phase.");

        // Bounds: the sign-in, and the scan step (20-minute scan plus 30-second kill grace).
        Assert.Equal("2", ReadTimeoutMinutes(workflow, "      - name: Sign in with the Development demo identity\n"));
        Assert.Equal("21", ReadTimeoutMinutes(workflow, "      - name: Run OWASP ZAP DAST scan (Development, authenticated)\n"));
        string scanStep = ReadStep(workflow, "Run OWASP ZAP DAST scan (Development, authenticated)");
        Assert.Contains("timeout --kill-after=30s 20m docker run", scanStep, StringComparison.Ordinal);
        Assert.Contains("--name reference-zap-development", scanStep, StringComparison.Ordinal);
        Assert.Contains("--network host", scanStep, StringComparison.Ordinal);
        Assert.Contains("zap.sh -cmd -silent -host 127.0.0.1 -port 8090", scanStep, StringComparison.Ordinal);
        Assert.Contains("-autorun /zap/plans/reference-development-authenticated.yaml", scanStep, StringComparison.Ordinal);
        AssertActiveScanCompletionChecked(scanStep);

        // The session: one demo sign-in with the administrator role and without the consequential capability, masked,
        // proven on the explorer, with the anonymous request challenged locally, and handed to ZAP by variable name for
        // localhost only. Exit code 2 (a plan warning, such as the authentication check) fails the job.
        string signInStep = ReadStep(workflow, "Sign in with the Development demo identity");
        Assert.Contains("http://localhost:8080/Account/DemoSignIn", signInStep, StringComparison.Ordinal);
        Assert.Contains("--data-urlencode 'administrator=true'", signInStep, StringComparison.Ordinal);
        Assert.DoesNotContain("consequentialCapability", signInStep, StringComparison.Ordinal);
        Assert.Contains("echo \"::add-mask::$token\"", signInStep, StringComparison.Ordinal);
        Assert.Contains("echo \"::add-mask::${pair#*=}\"", signInStep, StringComparison.Ordinal);
        Assert.Contains("Signed in as <strong>Governance demo actor</strong>", signInStep, StringComparison.Ordinal);
        Assert.Contains("data-can-view-evidence=\"true\"", signInStep, StringComparison.Ordinal);
        Assert.Contains("302:http://localhost:8080/Account/Login\\?*) ;;", signInStep, StringComparison.Ordinal);
        Assert.Contains("--env ZAP_AUTH_HEADER=Cookie", scanStep, StringComparison.Ordinal);
        Assert.Contains("--env ZAP_AUTH_HEADER_SITE=localhost", scanStep, StringComparison.Ordinal);
        Assert.Contains("--env ZAP_AUTH_HEADER_VALUE \\\n", scanStep, StringComparison.Ordinal);
        Assert.DoesNotContain("--env ZAP_AUTH_HEADER_VALUE=", workflow, StringComparison.Ordinal);
        Assert.Contains("2) echo \"::error title=OWASP ZAP::The automation plan stopped on a warning", scanStep, StringComparison.Ordinal);

        // The session-leak check runs on every scan outcome, including a cancellation after ZAP wrote its reports, in its
        // own step: it stops the scanner first, fails closed when the session is unavailable, and deletes every report
        // on a match. Only reports that passed it are uploaded.
        string leakCheckStep = ReadStep(workflow, "Check OWASP ZAP DAST reports for the session (Development, authenticated)");
        Assert.Contains("id: zap-development-leak-check", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("if: always() && steps.zap-development.outcome != 'skipped'", leakCheckStep, StringComparison.Ordinal);
        Assert.True(
            leakCheckStep.IndexOf("docker rm --force reference-zap-development", StringComparison.Ordinal) is >= 0 and var stop &&
                stop < leakCheckStep.IndexOf("grep --recursive --quiet --fixed-strings", StringComparison.Ordinal),
            "The leak check must stop the scanner before searching the reports.");
        Assert.Contains("echo \"::error title=OWASP ZAP::$1; the reports were deleted.\"", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("fail 'The scanner containers could not be listed for the leak check'", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("fail 'The scanner was still present during the leak check'", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("fail 'The session was unavailable for the leak check'", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("fail 'The session held no cookie value for the leak check'", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("0) fail 'A report contained the session cookie' ;;", leakCheckStep, StringComparison.Ordinal);
        Assert.Contains("*) fail 'A report could not be read for the leak check' ;;", leakCheckStep, StringComparison.Ordinal);

        // The cookie file ends without a newline, so the loop must also read the last value.
        Assert.Contains("while IFS= read -r value || [ -n \"$value\" ]; do", leakCheckStep, StringComparison.Ordinal);
        Assert.DoesNotContain("A report contained the session cookie", scanStep, StringComparison.Ordinal);

        // Results on every outcome, gated on unsuppressed Medium and High alerts, kept briefly, and unconditional removal
        // of the scanner and the session.
        Assert.Contains("if: always() && steps.zap-development.outcome != 'skipped'", workflow, StringComparison.Ordinal);
        string summaryStep = ReadStep(workflow, "Summarize OWASP ZAP DAST results (Development, authenticated)");
        Assert.Contains("-AllowedOrigin 'http://localhost:8080'", summaryStep, StringComparison.Ordinal);
        Assert.Contains("-CanaryUrl 'http://localhost:8080/governance-explorer?password=zap-passive-canary'", summaryStep, StringComparison.Ordinal);
        Assert.Contains("-FailOnRisk 'Medium'", summaryStep, StringComparison.Ordinal);
        string uploadStep = ReadStep(workflow, "Upload OWASP ZAP DAST reports (Development, authenticated)");
        Assert.Contains("name: dast-reference-development-authenticated", uploadStep, StringComparison.Ordinal);
        Assert.Contains("if: always() && steps.zap-development-leak-check.outcome == 'success'", uploadStep, StringComparison.Ordinal);
        Assert.Contains("retention-days: 7", uploadStep, StringComparison.Ordinal);
        string cleanupStep = ReadStep(workflow, "Remove OWASP ZAP container and Development session");
        Assert.Contains("if: always()", cleanupStep, StringComparison.Ordinal);
        Assert.Contains("docker rm --force reference-zap-development", cleanupStep, StringComparison.Ordinal);
        Assert.Contains("rm -rf \"$RUNNER_TEMP/development-session\"", cleanupStep, StringComparison.Ordinal);
        string teardownStep = ReadStep(workflow, "Remove containers and volumes");
        Assert.Contains("if: always()", teardownStep, StringComparison.Ordinal);
        Assert.Contains("docker compose down --volumes", teardownStep, StringComparison.Ordinal);

        // The plan: any warning stops it, and the first request, before the spider, is the authentication check.
        Assert.Contains("    failOnError: true\n    # ", plan, StringComparison.Ordinal);
        Assert.Contains("    failOnWarning: true\n", plan, StringComparison.Ordinal);
        int requestor = plan.IndexOf("  - type: requestor\n", StringComparison.Ordinal);
        int spider = plan.IndexOf("  - type: spider\n", StringComparison.Ordinal);
        int firstRequest = plan.IndexOf("      - url:", requestor, StringComparison.Ordinal);
        Assert.True(requestor >= 0 && requestor < spider, "The requestor must run before the spider.");
        Assert.StartsWith(
            "      - url: http://localhost:8080/governance-explorer\n" +
            "        name: authenticated-session-check\n" +
            "        method: GET\n" +
            "        responseCode: 200\n",
            plan[firstRequest..],
            StringComparison.Ordinal);

        // After the active scan and the reports, the plan proves the session again, so the scan cannot have lost it
        // unnoticed.
        int lastReport = plan.LastIndexOf("  - type: report\n", StringComparison.Ordinal);
        int recheckDelay = plan.LastIndexOf("  - type: delay\n", StringComparison.Ordinal);
        int recheck = plan.LastIndexOf("  - type: requestor\n", StringComparison.Ordinal);
        Assert.True(
            plan.IndexOf("  - type: activeScan\n", StringComparison.Ordinal) < lastReport && lastReport < recheckDelay &&
                recheckDelay < recheck,
            "The session re-check must run after the active scan, the reports, and a rate-limit delay.");
        Assert.EndsWith(
            "      - url: http://localhost:8080/governance-explorer\n" +
            "        name: authenticated-session-recheck\n" +
            "        method: GET\n" +
            "        responseCode: 200\n",
            plan.ReplaceLineEndings("\n"),
            StringComparison.Ordinal);

        // No session material, header injection, or sign-in in the plan: the session comes only from the environment.
        string[] planCode = [.. plan.Split('\n').Select(line => line.Trim()).Where(line => !line.StartsWith('#'))];
        Assert.DoesNotContain(planCode, line => line.StartsWith("headers:", StringComparison.Ordinal));
        Assert.DoesNotContain(planCode, line => line.Contains("replacer", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(planCode, line => line.Contains("ReferenceApplication.Web.Authentication", StringComparison.Ordinal));
        Assert.DoesNotContain(planCode, line => line.Contains("authentication:", StringComparison.Ordinal));

        Assert.Contains(
            "includePaths:\n        - \"^http://localhost:8080/.*$\"\n      excludePaths:\n",
            plan,
            StringComparison.Ordinal);
        // The exclusions are pinned as an exact set. Compared with the Production-shaped plan, the Development routes
        // that are registered here keep only their read-only lists and the pipeline snapshot in scope; every
        // state-changing, streaming, sign-in, and sign-out route stays excluded.
        string[] expectedExclusions =
        [
            "^http://localhost:8080/External/.*$",
            "^http://localhost:8080/signin-.*$",
            "^http://localhost:8080/signout-.*$",
            "^http://localhost:8080/Saml2.*$",
            "^http://localhost:8080/Account/Logout.*$",
            "^http://localhost:8080/Account/Demo.*$",
            "^http://localhost:8080/api/v[^/]+/governance-evidence/notifications.*$",
            "^http://localhost:8080/api/v[^/]+/governed-operations/.+$",
            "^http://localhost:8080/api/v[^/]+/acknowledgments.*$",
            "^http://localhost:8080/api/v[^/]+/capability-tokens.*$",
            "^http://localhost:8080/governance-explorer/reset-database.*$",
            "^http://localhost:8080/api/v[^/]+/governance-load-demonstration.*$",
            "^http://localhost:8080/api/v[^/]+/policy-simulator.*$",
            "^http://localhost:8080/api/v[^/]+/failure-scenarios/.+$",
            "^http://localhost:8080/api/v[^/]+/decision-replay/decisions/.+$",
        ];
        string[] exclusions = ReadPlanExclusions(plan);
        Assert.Equal(expectedExclusions.Order(StringComparer.Ordinal), exclusions);

        // The state-changing and streaming routes the Development host registers are excluded, and no seed is.
        Regex[] excluded = [.. exclusions.Select(pattern => new Regex(pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1)))];
        string[] mustBeExcluded =
        [
            "http://localhost:8080/Account/DemoSignIn",
            "http://localhost:8080/Account/Logout",
            "http://localhost:8080/governance-explorer/reset-database",
            "http://localhost:8080/api/v1/governance-load-demonstration/start",
            "http://localhost:8080/api/v1/governance-load-demonstration/cancel",
            "http://localhost:8080/api/v1/governance-load-demonstration/notifications",
            "http://localhost:8080/api/v1/governance-evidence/notifications",
            "http://localhost:8080/api/v1/failure-scenarios/delivery-fault",
            "http://localhost:8080/api/v1/failure-scenarios/runs/run-1/clear-delivery-fault",
            "http://localhost:8080/api/v1/decision-replay/decisions/receipt-1/replay",
            "http://localhost:8080/api/v1/policy-simulator/evaluate",
            "http://localhost:8080/api/v1/governed-operations/consequential",
            "http://localhost:8080/api/v1/acknowledgments",
            "http://localhost:8080/api/v1/capability-tokens",
            "http://localhost:8080/External/Challenge?provider=oidc",
        ];
        Assert.All(mustBeExcluded, url => Assert.Contains(excluded, regex => regex.IsMatch(url)));
        string[] seedUrls = ReadPlanSeedUrls(plan);
        Assert.All(seedUrls, url => Assert.DoesNotContain(excluded, regex => regex.IsMatch(url)));

        // 60 requests per 60 seconds on this host too: one request at a time, at most one every 1.1 seconds.
        AssertBoundedLoopbackOnlyGetPlan(plan, "reference-development-loopback", "1100");
    }

    /// <summary>
    /// Verifies that the OWASP ZAP baseline dispositions (#194, rollout stage 3) stay narrow and reviewable: every entry
    /// names one rule, one scan environment and one anchored URL on the loopback origin, carries a disposition, a
    /// justification, a code owner, a review-by date and a review condition, and no entry can match either passive-scan
    /// canary URL. Both CI scans apply the file for their own environment and fail on any unsuppressed Medium or High
    /// alert (rollout stage 5).
    /// </summary>
    [Fact]
    public void ZapBaselineDispositions_AreRuleAndUrlScopedJustifiedOwnedAndNeverSuppressTheCanary()
    {
        const string origin = "http://localhost:8080/";
        string[] environments = ["production-unauthenticated", "development-authenticated"];
        string[] dispositions = ["acceptable-platform-behavior", "scanner-limitation"];
        string[] summaryRationales = ["framework-antiforgery-metadata", "passive-canary-form-replay", "local-redirect-scanner-limitation"];
        string[] summaryReviewTriggers = ["antiforgery-context-changes", "canary-form-processing-changes", "local-redirect-handling-changes"];
        string[] requiredFields = ["pluginId", "environment", "urlPattern", "disposition", "rationale", "summaryRationale", "owner", "reviewBy", "reviewCondition", "summaryReviewTrigger"];
        string[] optionalFields = ["parameter", "confidence", "evidenceCondition"];
        string[] canaryUrls =
        [
            "http://localhost:8080/Account/Login?password=zap-passive-canary",
            "http://localhost:8080/governance-explorer?password=zap-passive-canary",
        ];
        string[] breadthProbes =
        [
            origin,
            origin + "referenceapplication-suppression-breadth-probe",
            origin + "referenceapplication-suppression-breadth-probe/nested?probe=1",
        ];
        string codeOwners = RepositoryFiles.ReadAllText(".github/CODEOWNERS");

        using var document = JsonDocument.Parse(RepositoryFiles.ReadAllText(".zap/alert-suppressions.json"));
        Assert.Equal(["suppressions"], document.RootElement.EnumerateObject().Select(property => property.Name));
        JsonElement[] entries = [.. document.RootElement.GetProperty("suppressions").EnumerateArray()];
        HashSet<string> keys = new(StringComparer.Ordinal);

        foreach (JsonElement entry in entries)
        {
            Assert.Equal(JsonValueKind.Object, entry.ValueKind);
            string[] names = [.. entry.EnumerateObject().Select(property => property.Name)];
            Assert.All(requiredFields, field => Assert.Contains(field, names));
            Assert.All(names, field => Assert.Contains(field, requiredFields.Concat(optionalFields)));
            Assert.All(entry.EnumerateObject(), property =>
            {
                Assert.Equal(JsonValueKind.String, property.Value.ValueKind);
                Assert.False(string.IsNullOrWhiteSpace(property.Value.GetString()), $"Disposition field '{property.Name}' must not be empty.");
            });

            string pluginId = entry.GetProperty("pluginId").GetString()!;
            string environment = entry.GetProperty("environment").GetString()!;
            string pattern = entry.GetProperty("urlPattern").GetString()!;
            Assert.Matches(ZapPluginIdRegex(), pluginId);
            Assert.Contains(environment, environments);
            Assert.Contains(entry.GetProperty("disposition").GetString(), dispositions);
            Assert.Contains(entry.GetProperty("summaryRationale").GetString(), summaryRationales);
            Assert.Contains(entry.GetProperty("summaryReviewTrigger").GetString(), summaryReviewTriggers);
            Assert.True(keys.Add($"{pluginId} {environment} {pattern}"), $"Duplicate disposition for rule {pluginId} in {environment}: {pattern}");

            // Justified, owned, and dated: a real explanation, an owner from CODEOWNERS, and a calendar review-by date.
            Assert.True(entry.GetProperty("rationale").GetString()!.Length >= 80, $"Rule {pluginId} {pattern} needs a substantive rationale.");
            string owner = entry.GetProperty("owner").GetString()!;
            Assert.StartsWith("@", owner, StringComparison.Ordinal);
            Assert.Contains(" " + owner, codeOwners, StringComparison.Ordinal);
            Assert.True(
                DateOnly.TryParseExact(entry.GetProperty("reviewBy").GetString(), "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out _),
                $"Rule {pluginId} {pattern} needs a yyyy-MM-dd review-by date.");

            // Rule and URL scoped: anchored at both ends, rooted at the loopback origin, one literal path, no alternation.
            Assert.Matches(ZapSuppressionPatternRegex(), pattern);
            Assert.DoesNotMatch(ZapUnescapedAlternationRegex(), pattern);
            var regex = new Regex(pattern, RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));
            Assert.All(breadthProbes, probe => Assert.False(regex.IsMatch(probe), $"Rule {pluginId} {pattern} is too broad: it matches {probe}."));

            // The canary can never be suppressed, for any rule.
            Assert.All(canaryUrls, canary => Assert.False(regex.IsMatch(canary), $"Rule {pluginId} {pattern} matches the passive-scan canary {canary}."));
        }

        JsonElement[] governanceExplorerDispositions =
        [
            .. entries.Where(entry =>
                entry.GetProperty("pluginId").GetString() == "10112" &&
                entry.GetProperty("urlPattern").GetString()!.Contains("governance-explorer", StringComparison.Ordinal)),
        ];
        Assert.NotEmpty(governanceExplorerDispositions);
        Assert.All(governanceExplorerDispositions, entry =>
            Assert.Equal("development-authenticated", entry.GetProperty("environment").GetString()));
        Assert.DoesNotContain(entries, entry =>
            entry.GetProperty("pluginId").GetString() == "10112" &&
            entry.GetProperty("environment").GetString() == "production-unauthenticated");

        Assert.All(entries.Where(entry => entry.GetProperty("pluginId").GetString() == "6"), entry =>
        {
            Assert.Equal("Low", entry.GetProperty("confidence").GetString());
            Assert.Equal("empty", entry.GetProperty("evidenceCondition").GetString());
            Assert.False(string.IsNullOrWhiteSpace(entry.GetProperty("parameter").GetString()));
        });

        // Both scans apply the file for their own environment and gate on unsuppressed Medium and High alerts (stage 5).
        string workflow = RepositoryFiles.ReadAllText(_ciWorkflowPath);
        foreach ((string step, string environment) in new[]
        {
            ("Summarize OWASP ZAP DAST results (Development, authenticated)", "development-authenticated"),
            ("Summarize OWASP ZAP DAST results (Production-shaped, unauthenticated)", "production-unauthenticated"),
        })
        {
            string summaryStep = ReadStep(workflow, step);
            Assert.Contains("-SuppressionsPath './.zap/alert-suppressions.json'", summaryStep, StringComparison.Ordinal);
            Assert.Contains($"-Environment '{environment}'", summaryStep, StringComparison.Ordinal);
            Assert.Contains("-FailOnRisk 'Medium'", summaryStep, StringComparison.Ordinal);
            Assert.DoesNotContain("-FailOnRisk 'Low'", summaryStep, StringComparison.Ordinal);
        }
    }

    /// <summary>
    /// Verifies that the OWASP ZAP controlled regression (#194, rollout stage 4) left nothing behind and stays covered:
    /// the scanned hosts never switch security headers off through Compose or the workflow, the shipped defaults keep
    /// them on, and the summary self-test that CI runs keeps the regression's real alerts as a fixture.
    /// </summary>
    [Fact]
    public void ZapControlledRegression_IsRemovedFromTheScannedHostsAndKeptAsASelfTestFixture()
    {
        // The test-only insecure response was a SecurityHeaders override on a throwaway branch. No scanned host may carry
        // one, so the scans observe the headers the application ships with.
        foreach (string path in new[] { "docker-compose.yml", "docker-compose.production.yml", _ciWorkflowPath })
        {
            Assert.DoesNotContain("SecurityHeaders", RepositoryFiles.ReadAllText(path), StringComparison.OrdinalIgnoreCase);
        }

        // Configuration keys bind case-insensitively, so every spelling of the section counts as an override.
        Assert.DoesNotContain("SecurityHeaders", RepositoryFiles.ReadAllText("src/ReferenceApplication.Web/appsettings.Development.json"), StringComparison.OrdinalIgnoreCase);
        using (var settings = JsonDocument.Parse(RepositoryFiles.ReadAllText("src/ReferenceApplication.Web/appsettings.json")))
        {
            JsonElement headers = settings.RootElement.GetProperty("ReferenceApplication").GetProperty("SecurityHeaders");
            Assert.True(headers.GetProperty("Enabled").GetBoolean());
            Assert.True(headers.GetProperty("EnableContentSecurityPolicy").GetBoolean());
        }

        // The self-test keeps the real regression report and its expected Medium gate result.
        string summaryScript = RepositoryFiles.ReadAllText("scripts/Write-ZapDastSummary.ps1");
        Assert.Contains("Controlled regression (#194, rollout stage 4)", summaryScript, StringComparison.Ordinal);
        Assert.Contains("'Medium 10020 4, Medium 10038 5'", summaryScript, StringComparison.Ordinal);
        Assert.Contains("./scripts/Write-ZapDastSummary.ps1 -SelfTest", RepositoryFiles.ReadAllText(_ciWorkflowPath), StringComparison.Ordinal);

        // The evidence is documented with its run links.
        string documentation = RepositoryFiles.ReadAllText("docs/dynamic-application-security-testing.md");
        Assert.Contains("## Controlled regression", documentation, StringComparison.Ordinal);
        Assert.Contains("https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46195358284", documentation, StringComparison.Ordinal);
    }

    private static void AssertBoundedLoopbackOnlyGetPlan(string plan, string context, string delayInMs)
    {
        Assert.Contains("postForm: false", plan, StringComparison.Ordinal);
        Assert.Contains("scanOnlyInScope: true", plan, StringComparison.Ordinal);
        AssertBoundedActiveScan(plan, context, delayInMs);

        // Every URL ZAP requests directly (context URLs, the spider seed, and requestor seeds) is on the loopback origin,
        // so no seed can contact the identity provider or any other host, with or without a path. Encoded parameter
        // values, such as the non-local returnUrl fixture, are not URLs and are not matched here.
        string[] planLines = [.. plan.Split('\n').Select(line => line.Trim())];
        string[] seedUrls = ReadPlanSeedUrls(plan);
        Assert.NotEmpty(seedUrls);
        Assert.All(seedUrls, url => Assert.StartsWith("http://localhost:8080/", url, StringComparison.Ordinal));
        Assert.DoesNotContain(
            planLines.Where(line => !line.StartsWith('#')),
            line => line.Contains("identity.example.invalid", StringComparison.OrdinalIgnoreCase));

        // Requestor seeds are read-only.
        string[] methods = [.. planLines.Where(line => line.StartsWith("method:", StringComparison.Ordinal))];
        Assert.NotEmpty(methods);
        Assert.All(methods, method => Assert.Equal("method: GET", method));
    }

    /// <summary>
    /// The active scan (#194) runs once, after discovery and passive analysis and before the export and reports, behind a
    /// delay that lets the discovery requests' rate-limit window expire. It is bound to the plan's loopback context,
    /// time-bounded, single-threaded and throttled, and its policy is an allowlist: every rule is off unless listed, and
    /// no out-of-band, remote-inclusion, state-changing-method, persistent, or time-based rule is listed.
    /// </summary>
    private static void AssertBoundedActiveScan(string plan, string context, string delayInMs)
    {
        Assert.Single(plan.Split('\n'), line => line.TrimEnd() == "  - type: activeScan");
        int passiveWait = plan.IndexOf("  - type: passiveScan-wait\n", StringComparison.Ordinal);
        int delay = plan.IndexOf("  - type: delay\n", StringComparison.Ordinal);
        int activeScan = plan.IndexOf("  - type: activeScan\n", StringComparison.Ordinal);
        int export = plan.IndexOf("  - type: export\n", StringComparison.Ordinal);
        int report = plan.IndexOf("  - type: report\n", StringComparison.Ordinal);
        Assert.True(
            passiveWait >= 0 && passiveWait < delay && delay < activeScan && activeScan < export && export < report,
            "The active scan must follow discovery, passive analysis and the rate-limit delay, and precede the export and reports.");
        Assert.Contains("  - type: delay\n    parameters:\n      time: \"01:05\"", plan, StringComparison.Ordinal);

        string job = plan[activeScan..export];
        Assert.Contains($"      context: {context}\n", job, StringComparison.Ordinal);
        Assert.Contains("      maxScanDurationInMins: 6\n", job, StringComparison.Ordinal);
        Assert.Contains("      maxRuleDurationInMins: 2\n", job, StringComparison.Ordinal);
        Assert.Contains("      threadPerHost: 1\n", job, StringComparison.Ordinal);
        Assert.Contains($"      delayInMs: {delayInMs}\n", job, StringComparison.Ordinal);
        Assert.Contains("      addQueryParam: false\n", job, StringComparison.Ordinal);
        Assert.Contains("      handleAntiCSRFTokens: false\n", job, StringComparison.Ordinal);
        Assert.Contains("      scanHeadersAllRequests: false\n", job, StringComparison.Ordinal);
        Assert.Contains("      injectPluginIdInHeader: true\n", job, StringComparison.Ordinal);
        // 0 = no cap, so the reports and the alert gate see every active-scan instance.
        Assert.Contains("      maxAlertsPerRule: 0\n", job, StringComparison.Ordinal);
        Assert.Contains("      defaultStrength: low\n", job, StringComparison.Ordinal);
        // Quoted, because ZAP reads plans as YAML 1.1, where an unquoted off is the boolean false.
        Assert.Contains("      defaultThreshold: \"off\"", job, StringComparison.Ordinal);
        Assert.DoesNotContain("defaultThreshold: off", job, StringComparison.Ordinal);
        string[] jobCode = [.. job.Split('\n').Select(line => line.Trim()).Where(line => !line.StartsWith('#'))];
        Assert.DoesNotContain(jobCode, line => line.StartsWith("policy:", StringComparison.Ordinal));
        Assert.DoesNotContain(jobCode, line => line.StartsWith("url:", StringComparison.Ordinal));
        Assert.DoesNotContain(jobCode, line => line.StartsWith("alertTags:", StringComparison.Ordinal));
        Assert.DoesNotContain(jobCode, line => line.StartsWith("strength:", StringComparison.Ordinal));
        Assert.All(
            jobCode.Where(line => line.StartsWith("threshold:", StringComparison.Ordinal)),
            line => Assert.Equal("threshold: medium", line));

        int[] expectedRules = [0, 6, 10045, 20019, 30001, 30002, 40003, 40008, 40009, 40012, 40018, 40028, 40029, 40032, 40034, 90019, 90020, 90024, 90035];
        int[] rules = [.. jobCode
            .Where(line => line.StartsWith("- id:", StringComparison.Ordinal))
            .Select(line => int.Parse(line[5..].Trim(), CultureInfo.InvariantCulture))];
        Assert.Equal(expectedRules, rules);

        // Rules that must never be enabled: remote file inclusion and out-of-band callbacks, which make the target or ZAP
        // contact an external service; persistent XSS, which stores payloads; state-changing HTTP methods and
        // GET-for-POST; and time-based or blind variants.
        int[] forbiddenRules = [7, 10058, 40014, 40016, 40017, 40019, 40020, 40021, 40022, 40024, 40027, 40031, 40043, 40046, 40047, 90023, 90028, 90036, 90037];
        Assert.Empty(rules.Intersect(forbiddenRules));
    }

    private static void AssertActiveScanCompletionChecked(string scanStep)
    {
        Assert.Contains("2>&1 | tee \"$report_dir/zap-output.log\" || exit_code=$?", scanStep, StringComparison.Ordinal);
        Assert.Contains("grep --quiet --fixed-strings 'Unrecognised active scan rule ID' \"$report_dir/zap-output.log\"", scanStep, StringComparison.Ordinal);
        Assert.Contains("if ! grep --quiet --extended-regexp '^Job activeScan finished' \"$report_dir/zap-output.log\"", scanStep, StringComparison.Ordinal);
    }

    private static string[] ReadPlanExclusions(string plan)
    {
        int excludeStart = plan.IndexOf("      excludePaths:\n", StringComparison.Ordinal);
        int excludeEnd = plan.IndexOf("\n  parameters:", excludeStart, StringComparison.Ordinal);
        Assert.True(excludeStart >= 0 && excludeEnd > excludeStart, "The plan's excludePaths block was not found.");
        return [.. plan[excludeStart..excludeEnd]
            .Split('\n')
            .Select(line => line.Trim())
            .Where(line => line.StartsWith("- \"", StringComparison.Ordinal))
            .Select(line => line[3..^1])
            .Order(StringComparer.Ordinal)];
    }

    private static string[] ReadPlanSeedUrls(string plan)
    {
        return [.. plan.Split('\n')
            .Select(line => line.Trim())
            .Where(line => !line.StartsWith('#'))
            .Select(line => line.StartsWith("url:", StringComparison.Ordinal) ? line[4..].Trim()
                : line.StartsWith("- url:", StringComparison.Ordinal) ? line[6..].Trim()
                : line.StartsWith("- http", StringComparison.Ordinal) ? line[2..].Trim()
                : null)
            .OfType<string>()];
    }

    private static string ReadStep(string workflow, string stepName)
    {
        string nameLine = $"      - name: {stepName}\n";
        int start = workflow.IndexOf(nameLine, StringComparison.Ordinal);
        Assert.True(start >= 0, $"Workflow step '{stepName}' was not found.");
        int end = workflow.IndexOf("\n      - name:", start + nameLine.Length, StringComparison.Ordinal);
        int nextComment = workflow.IndexOf("\n      # ", start + nameLine.Length, StringComparison.Ordinal);
        if (nextComment >= 0 && (end < 0 || nextComment < end))
        {
            end = nextComment;
        }

        return end < 0 ? workflow[start..] : workflow[start..end];
    }

    private static string ReadTimeoutMinutes(string workflow, string nameLine)
    {
        int start = workflow.IndexOf(nameLine, StringComparison.Ordinal);
        Assert.True(start >= 0, $"Workflow entry '{nameLine.Trim()}' was not found.");
        int bodyStart = start + nameLine.Length;
        int nextStep = workflow.IndexOf("\n      - name:", bodyStart, StringComparison.Ordinal);
        int nextKey = workflow.IndexOf("timeout-minutes:", bodyStart, StringComparison.Ordinal);
        Assert.True(nextKey >= 0 && (nextStep < 0 || nextKey < nextStep), $"'{nameLine.Trim()}' has no timeout-minutes.");
        int lineEnd = workflow.IndexOf('\n', nextKey);
        return workflow[(nextKey + "timeout-minutes:".Length)..lineEnd].Trim();
    }

    private static void AssertBaselinesInRange(string scope, JsonElement baseline)
    {
        foreach (string kind in new[] { "line", "branch" })
        {
            decimal value = baseline.GetProperty(kind).GetDecimal();
            Assert.True(value is > 0m and <= 100m, $"The {kind} baseline for {scope} must be above 0 and at most 100.");
        }
    }

    private static List<(string Context, int? IntegrationId)> ReadRequiredChecks()
    {
        using var ruleset = JsonDocument.Parse(RepositoryFiles.ReadAllText(_mainRulesetPath));

        JsonElement statusChecks = ruleset.RootElement
            .GetProperty("rules")
            .EnumerateArray()
            .Single(rule => rule.GetProperty("type").GetString() == "required_status_checks")
            .GetProperty("parameters")
            .GetProperty("required_status_checks");

        return [.. statusChecks.EnumerateArray().Select(check => (
            check.GetProperty("context").GetString() ?? string.Empty,
            check.TryGetProperty("integration_id", out JsonElement integrationId) ? integrationId.GetInt32() : (int?)null))];
    }

    // Job names are the four-space-indented `name:` keys directly under each job; step names are indented further.
    [GeneratedRegex(@"^    name:\s*(?<name>.+?)\s*$", RegexOptions.Multiline)]
    private static partial Regex JobNameRegex();

    // The official ZAP image, pinned by an immutable sha256 digest rather than a mutable tag.
    [GeneratedRegex(@"^  ZAP_IMAGE: ghcr\.io/zaproxy/zaproxy@sha256:[0-9a-f]{64} # \d+\.\d+\.\d+ \(stable\)$", RegexOptions.Multiline)]
    private static partial Regex ZapImageRegex();

    [GeneratedRegex(@"^\d+$")]
    private static partial Regex ZapPluginIdRegex();

    // A baseline disposition URL pattern: the literal loopback origin, one literal path (letters, digits, '/', '_', '~',
    // '%', '-', or escaped '.' and '-'), and an optional query part after an escaped '?', anchored at both ends.
    [GeneratedRegex(@"^\^http://localhost:8080/[A-Za-z0-9_~-](?:[A-Za-z0-9_~%/-]|\\[.\-])*(?:\\\?.*)?(?<!\\)\$$")]
    private static partial Regex ZapSuppressionPatternRegex();

    [GeneratedRegex(@"(?<!\\)(?:\\\\)*\|")]
    private static partial Regex ZapUnescapedAlternationRegex();
}
