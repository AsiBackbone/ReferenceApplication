# Dynamic Application Security Testing

CI runs an [OWASP ZAP](https://www.zaproxy.org/) scan that observes ReferenceApplication as an external client. The
scan was authorized by [AsiBackbone Organization Discussion #73](https://github.com/orgs/AsiBackbone/discussions/73)
and is tracked by [issue #194](https://github.com/AsiBackbone/ReferenceApplication/issues/194). It follows the NCAT
pilot ([NetCoreApplicationTemplate#767](https://github.com/AsiBackbone/NetCoreApplicationTemplate/issues/767)): the
same pinned scanner, the same loopback-only boundary, the same post-scan scope guard and passive-scan canary, and the
same staged rollout.

The scan is in **rollout stage 1: report-only**. It covers the Production-shaped host, unauthenticated. Alerts of any
risk are published for triage and never fail CI yet. The scope guard and the canary do fail CI.

ReferenceApplication remains a non-production integration example. This scan is additional runtime evidence about a
disposable CI host. It is not a security certification of the example or of any deployment built from it.

## What is scanned

The `Container smoke test` job in `.github/workflows/ci.yml` starts the Production-shaped host from
`docker-compose.yml` and `docker-compose.production.yml`, with throwaway secrets generated in
`$RUNNER_TEMP/production-secrets`, and waits for `/health/ready`. It then:

1. checks with `curl` that anonymous requests for a protected page (`/governance-explorer`) and a protected API
   (`/api/v1/governance-evidence/...`) are challenged locally: answered with `401` or `403`, or with the cookie scheme's
   `302` to `/Account/Login` on the same origin. Content, or a redirect anywhere else, such as toward the external
   provider, fails the job;
2. runs the ZAP plan `.zap/reference-production-unauthenticated.yaml`;
3. summarizes and uploads the reports; and
4. continues with the existing Production posture assertions and the unconditional teardown.

The Production-shaped host has an OpenID Connect provider configured at `https://identity.example.invalid`, no demo
identity, and every Development-only demonstration feature switched off. Scanning it exercises the externally visible
behavior an operator would deploy: security headers, cookies, redirects, error handling, health endpoints, public API
responses (including the deprecated API version), host filtering, and the anonymous authorization challenge.

## Scope boundary

The scan is loopback-only and disposable by construction:

* The only target is `http://localhost:8080`. Compose publishes that port on `127.0.0.1` only, and ZAP reaches it
  through `--network host`. The host name is `localhost` because the Production-shaped host accepts only that `Host`
  header.
* The ZAP context includes only `http://localhost:8080/.*`. The spider does not leave that context, and passive rules
  analyze in-scope traffic only.
* ZAP never follows the OpenID Connect challenge, so it never contacts `identity.example.invalid`, a public site, a
  CDN, or any third party. The default challenge scheme is the local cookie, which redirects to `/Account/Login` on the
  same origin, and the only route that issues the external challenge is excluded (see the table below).
* Excludes apply only to URLs the spider discovers. ZAP requests the context URLs, the spider seed, and the requestor
  URLs directly. They are limited to anonymous routes that answer without redirecting, plus `/governance-explorer`,
  whose challenge is checked first and can redirect only to `/Account/Login` on the same origin.
* ZAP runs with `-silent`, which stops update checks and other unsolicited requests. Its own proxy listens on
  `127.0.0.1:8090`, because the application already holds port 8080 on the host network. The ZAP container receives no
  application secret.
* After the scan, `scripts/Write-ZapDastSummary.ps1` checks every site and alert instance in the JSON report, and every
  URL in ZAP's session, exported as a plain URL list. **Any URL outside `http://localhost:8080` fails the job,** whatever
  the alerts say. The scope guard detects an out-of-scope request after the fact; the seed and exclusion rules above are
  what prevent one.
* Never point the plan at a shared, public, or production deployment. A scan of any other environment needs its own
  authorization.

### Exclusions

Every exclusion in the plan, and why:

| Pattern (under `http://localhost:8080`) | Reason |
|:---|:---|
| `/External/*` | Issues the challenge that redirects to the external identity provider |
| `/signin-*`, `/signout-*`, `/Saml2*` | Receive the external provider's callbacks and sign-out responses |
| `/Account/Logout*` | Changes session state. POST-only and requires an authenticated session |
| `/api/v*/governance-evidence/notifications*` | Server-sent event stream that holds the connection open |
| `/api/v*/governed-operations/*` | Consequential and governed operations. POST-only and authenticated. The read-only `/api/v1/governed-operations` description stays in scope |
| `/api/v*/acknowledgments*`, `/api/v*/capability-tokens*` | State-changing acknowledgment submission and capability-token issuance |
| `/Account/Demo*`, `/governance-explorer/reset-database*` | Development-only demo sign-in and demonstration database reset |
| `/api/v*/governance-load-demonstration*` | Development-only load demonstration: start, cancel, and its event stream |
| `/api/v*/failure-scenarios*` | Development-only failure controls |
| `/api/v*/decision-replay*` | Development-only decision replay |
| `/api/v*/policy-simulator*`, `/api/v*/pipeline-inspector*` | Development-only simulator and inspector |

Production never registers the Development-only routes, and the posture step asserts that no Development-only
component is registered. They are excluded anyway, so a regression that registered one could not be driven by the
scanner.

## Scan configuration

The plan uses the ZAP Automation Framework. Stage 1 runs these jobs:

| Job | Purpose | Bound |
|:---|:---|:---|
| `passiveScan-config` | Passive rules scan in-scope traffic only, with no per-rule alert cap | - |
| `requestor` | Requests the passive-scan canary (below), then seeds health probes, public API routes (including the deprecated `v0.9` version), the challenged `/governance-explorer`, and error paths: an unknown route, a direct request for the error page, and a non-local `returnUrl` that the login page rejects with `400` | - |
| `spider` | Starts at `/` and discovers linked pages with GET requests. Forms are parsed but never submitted | 3 minutes, depth 5 |
| `passiveScan-wait` | Waits for passive analysis to finish | 3 minutes |
| `export` | Writes every URL in the session to `reference-production-unauthenticated-urls.txt` for the scope guard | - |
| `report` | Writes `reference-production-unauthenticated-report.json` and `.html` | - |

There is no active scan. A strictly time-bounded active scan may be introduced only after the target and exclusions
are proven by the report-only runs.

The whole container run is bounded by `timeout 12m`, the step has a 13-minute `timeout-minutes` backstop, and the job
has a 35-minute bound. ZAP exit code `2` (plan warnings) is reported as a workflow warning. Any other non-zero exit code,
including a timeout, fails the job.

The scan and the posture assertions share one rate-limit partition (60 requests in a fixed 60-second window). A
separate step, bounded at 2 minutes, therefore waits 60 seconds before the posture assertions, so they are never
answered with `429`. The wait is outside the scan step, so it never counts against the scan's bound. Some scanner
requests may themselves be answered with `429`; that is the host's documented rate limiting, and the reports show it.

The image is the official ZAP stable image, `ghcr.io/zaproxy/zaproxy`, pinned by immutable digest in the `ZAP_IMAGE`
variable at the top of `ci.yml`, with a trailing comment recording the matching version. It is the same digest the NCAT
pilot uses. When updating it, resolve the new `stable` digest and update the digest and the comment together.

### Passive-scan canary

A report with no alerts is only meaningful if the passive scanner actually analyzed the traffic. The requestor therefore
first requests `/Account/Login?password=zap-passive-canary`. The login page ignores the synthetic parameter, but ZAP
rule 10024 (*Information Disclosure - Sensitive Information in URL*) always flags it. The summary script **fails the job
if rule 10024 raised no alert on that URL**. The canary appears in the report as a single Informational alert. Triage
records it as an intentional fixture, not a finding.

## Results

The job publishes:

* A **job summary** with the environment (Production-shaped), authentication state (unauthenticated), revision,
  scanner image digest, ZAP version, scan duration, number of requested URLs, scope-guard and canary results, and
  alert counts by risk with one row per alert type.
* A **`dast-reference-production-unauthenticated` artifact** with the JSON and HTML reports, the URL list, and the
  summary. It is kept for 7 days and uploaded on both success and failure.

The job keeps `permissions: contents: read`. The scanner never creates or updates GitHub issues, and it never uploads
results to code scanning. The reports contain responses from a host with throwaway secrets only; the secrets
themselves are masked in the log, are never passed to ZAP, and are never uploaded.

## Cleanup

The ZAP container runs with `--rm` and a fixed name, `reference-zap-production`. A `Remove OWASP ZAP container` step
runs with `always()` and force-removes it. The existing `Remove Production containers, volumes, and secrets` step also
runs with `always()`: it removes the application containers, their volumes, and `$RUNNER_TEMP/production-secrets`. Both
run after a successful, failed, timed-out, or cancelled scan.

## Local reproduction

Prerequisites: Docker on Linux (or Docker Desktop with host networking enabled), OpenSSL, and PowerShell 7. From the
repository root, create the throwaway secrets exactly as the `Prepare test-only Production secrets` step in `ci.yml`
does, with `RUNNER_TEMP` set to a scratch directory outside the repository. Then:

```bash
compose=(docker compose --env-file "$RUNNER_TEMP/production-secrets/production.env" \
  -f docker-compose.yml -f docker-compose.production.yml)
"${compose[@]}" up --build --detach
curl --fail --retry 30 --retry-delay 2 --retry-all-errors http://localhost:8080/health/ready

mkdir -p ./artifacts/dast/production-unauthenticated && chmod 0777 ./artifacts/dast/production-unauthenticated
ZAP_IMAGE="$(sed -n 's/^  ZAP_IMAGE: \([^ ]*\).*/\1/p' .github/workflows/ci.yml)"
docker run --rm --network host \
  --volume "$PWD/.zap:/zap/plans:ro" \
  --volume "$PWD/artifacts/dast/production-unauthenticated:/zap/wrk:rw" \
  "$ZAP_IMAGE" zap.sh -cmd -silent -host 127.0.0.1 -port 8090 \
  -autorun /zap/plans/reference-production-unauthenticated.yaml

pwsh ./scripts/Write-ZapDastSummary.ps1 \
  -ReportPath ./artifacts/dast/production-unauthenticated/reference-production-unauthenticated-report.json \
  -UrlListPath ./artifacts/dast/production-unauthenticated/reference-production-unauthenticated-urls.txt \
  -CanaryUrl 'http://localhost:8080/Account/Login?password=zap-passive-canary'

"${compose[@]}" down --volumes
rm -rf "$RUNNER_TEMP/production-secrets"
```

Run `./scripts/Write-ZapDastSummary.ps1 -SelfTest` after changing the summary, scope-guard, canary, gate, or
suppression logic. CI runs it in the `Build and test` job, so a regression fails CI even if no scan runs.

## Alert triage

Classify every alert in the report into exactly one category:

| Category | Meaning | Action |
|:---|:---|:---|
| Defect | The host behaves insecurely | Fix it with a test through the normal issue and PR process. Report anything exploitable privately under `SECURITY.md` instead of in a public issue |
| Acceptable platform behavior | Intended ASP.NET Core or application behavior that the rule does not account for | Record a narrow suppression (stage 3) |
| Scanner limitation | A false positive or a rule that cannot judge this response correctly | Record a narrow suppression (stage 3) |
| Out of scope | The finding concerns something the scan does not assure, such as an excluded route | Document it. Do not widen the scan to chase it |

The summary script already supports rule- and URL-scoped suppressions with a rationale, an owner, and a review
condition, and rejects broad patterns. The suppression file and the alert gate are introduced in the later stages.

## Rollout

1. **Production-shaped, unauthenticated, report-only (current).** Bounded spider and passive analysis, reports, job
   summary, anonymous-challenge check, scope guard, and passive-scan canary.
2. **Development, authenticated, report-only (planned).** `.zap/reference-development-authenticated.yaml` will scan a
   separately bounded Development/demo host on fresh disposable data. It must establish a synthetic session at runtime,
   mask it, never commit a cookie or token, and prove authentication on one harmless authenticated route before
   crawling; a failed sign-in must fail or skip, never scan as anonymous.
3. **Human review and narrow baseline dispositions** in a reviewed suppression file.
4. **Controlled regression** proving that an unsuppressed alert is detected, using a test-only insecure response that
   is removed afterwards.
5. **Enforcement** for new unsuppressed Medium and High alerts only.

## Limits of the assurance

This scan supports a narrow claim: an unauthenticated ZAP spider and passive analysis of the Production-shaped CI host,
on loopback, found the reported alerts. It does not show that the application, or any deployment built from it, is
secure.

In particular, the scan does not cover:

* authenticated pages, or any authorization rule behind the sign-in, until stage 2;
* the excluded routes listed above;
* active attacks such as injection, until a bounded active scan is added;
* TLS, the ingress proxy, real identity providers, or hosting infrastructure; or
* AsiBackbone governance decisions, business rules, and abuse cases, which need authorization tests, threat modeling,
  and manual review.

DAST complements rather than replaces those, code review, dependency and container scanning, and the repository
[security policy](https://github.com/AsiBackbone/ReferenceApplication/blob/main/SECURITY.md).
