# Dynamic Application Security Testing

CI runs [OWASP ZAP](https://www.zaproxy.org/) scans that observe ReferenceApplication as an external client. The
scans were authorized by [AsiBackbone Organization Discussion #73](https://github.com/orgs/AsiBackbone/discussions/73)
and are tracked by [issue #194](https://github.com/AsiBackbone/ReferenceApplication/issues/194). They follow the NCAT
pilot ([NetCoreApplicationTemplate#767](https://github.com/AsiBackbone/NetCoreApplicationTemplate/issues/767)): the
same pinned scanner, the same loopback-only boundary, the same post-scan scope guard and passive-scan canary, and the
same staged rollout.

The scans **enforce an alert gate** (rollout stage 5; see [Rollout](#rollout)). Two disposable hosts are scanned in the
`Container smoke test` job:

| Phase | Host | Authentication | Plan |
|:---|:---|:---|:---|
| 1 | Development (`docker-compose.yml`, demo identity enabled) | Signed in as the Development demo identity | `.zap/reference-development-authenticated.yaml` |
| 2 | Production-shaped (`docker-compose.yml` and `docker-compose.production.yml`, throwaway secrets) | Unauthenticated | `.zap/reference-production-unauthenticated.yaml` |

Each of these fails CI:

* a Medium or High alert with an instance that the reviewed [baseline dispositions](#baseline-dispositions) for that
  scan do not cover;
* the scope guard;
* the passive-scan canary; and
* a Development session that cannot be proven before crawling.

Low and Informational alerts are published for triage but never fail CI. See [Alert gate](#alert-gate).

ReferenceApplication remains a non-production integration example. These scans are additional runtime evidence about
disposable CI hosts. They are not a security certification of the example or of any deployment built from it.

## What is scanned

### Development host, authenticated

The job serves the Development host from `docker-compose.yml` with the Development demo identity enabled, on Compose
volumes created earlier in the same job, and asserts that the demo identity is registered. Then:

1. **Sign in with the Development demo identity** requests `/Account/Login`, reads the antiforgery token from the demo
   identity form, and posts it once to `/Account/DemoSignIn` with the administrator role and **without** the
   `referenceapplication.consequential.execute` capability. The demo identity has no password; it is the existing
   Development-only control, and no credential, cookie, or token is committed anywhere. The antiforgery token and every
   authentication cookie value are masked in the log as soon as they are read.
2. The same step **proves authentication before any crawling**: with the session cookie, `/governance-explorer` must
   answer `200` and render the demo actor (`Signed in as Governance demo actor`) with the administrator view. Without
   the cookie, the same request must be challenged with the cookie scheme's `302` to `/Account/Login` on the same
   origin. Anything else fails the job before ZAP starts.
3. ZAP runs `.zap/reference-development-authenticated.yaml` with the session (see [Session handling](#session-handling)).
   Its first request repeats the authentication check from inside ZAP: `/governance-explorer` must answer `200`. A
   different status is a plan warning, the plan sets `failOnWarning: true`, so ZAP stops before the spider, and the
   workflow fails on that exit code. A failed or expired session therefore never scans as anonymous.
4. The job summarizes and uploads the reports, removes the ZAP container and the session, and then removes the
   Development containers **and their volumes** before the Production-shaped phase starts on fresh volumes.

The Development host registers the demonstration features that Production never does: the governance explorer's
demonstration controls, the pipeline inspector, failure scenarios, decision replay, the policy simulator, and the
load demonstration. The scan covers their read-only, authenticated surface: the explorer page and its administrator
view, the pipeline snapshot, the failure-scenario and decision-replay lists, an evidence lookup that answers `404`,
the account pages while signed in, health probes, public API behavior, and error handling.

### Production-shaped host, unauthenticated

The job then starts the Production-shaped host from `docker-compose.yml` and `docker-compose.production.yml`, with
throwaway secrets generated in `$RUNNER_TEMP/production-secrets`, and waits for `/health/ready`. It then:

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

## Session handling

The Development session is synthetic, short-lived, and bound to a disposable host:

* It is created at runtime by the workflow, never by ZAP, through the existing Development demo identity. ZAP never
  signs in or out: `/Account/Demo*` and `/Account/Logout*` are excluded, and ZAP sends GET requests only.
* Only the authentication cookie (or its chunks) is kept, as a `Cookie` header value in
  `$RUNNER_TEMP/development-session/cookie-header`, in a directory readable by the runner user only. The sign-in
  response headers, the antiforgery cookie jar, and the explorer page used for verification are deleted as soon as
  they have been read.
* ZAP receives the value through its built-in `ZAP_AUTH_HEADER`, `ZAP_AUTH_HEADER_VALUE`, and `ZAP_AUTH_HEADER_SITE`
  environment variables. The value is passed to `docker run` by variable name, so it never appears on a command line,
  and ZAP adds it only to requests whose host is `localhost`. The plan itself contains no session material, header
  rule, or authentication configuration.
* After the scan, the step searches every report file for each cookie value. If one is found, all reports are
  deleted before upload and the job fails.
* The cookie is protected by the Development host's data-protection key ring, which lives on a Compose volume that the
  job removes after the phase. The `Remove OWASP ZAP container and Development session` step deletes
  `$RUNNER_TEMP/development-session` on every outcome.

## Scope boundary

Both scans are loopback-only and disposable by construction:

* The only target is `http://localhost:8080`. Compose publishes that port on `127.0.0.1` only, and ZAP reaches it
  through `--network host`. The host name is `localhost` because the Production-shaped host accepts only that `Host`
  header.
* Each ZAP context includes only `http://localhost:8080/.*`. The spider does not leave that context, and passive rules
  analyze in-scope traffic only.
* ZAP never follows the OpenID Connect challenge, so it never contacts `identity.example.invalid`, a public site, a
  CDN, or any third party. The default challenge scheme is the local cookie, which redirects to `/Account/Login` on the
  same origin, and the only route that issues the external challenge is excluded (see the tables below).
* Excludes apply only to URLs the spider discovers. ZAP requests the context URLs, the spider seed, and the requestor
  URLs directly. In the Production-shaped plan they are limited to anonymous routes that answer without redirecting,
  plus `/governance-explorer`, whose challenge is checked first and can redirect only to `/Account/Login` on the same
  origin. In the Development plan they are limited to read-only routes, none of which matches an exclusion; a test
  enforces that.
* ZAP runs with `-silent`, which stops update checks and other unsolicited requests. Its own proxy listens on
  `127.0.0.1:8090`, because the application already holds port 8080 on the host network. The Production-shaped scan
  receives no application secret; the Development scan receives only the session cookie described above.
* After each scan, `scripts/Write-ZapDastSummary.ps1` checks every site and alert instance in the JSON report, and every
  URL in ZAP's session, exported as a plain URL list. **Any URL outside `http://localhost:8080` fails the job,** whatever
  the alerts say. The scope guard detects an out-of-scope request after the fact; the seed and exclusion rules are what
  prevent one.
* Never point either plan at a shared, public, or production deployment. A scan of any other environment needs its own
  authorization.

### Production-shaped exclusions

Every exclusion in `.zap/reference-production-unauthenticated.yaml`, and why:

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

### Development exclusions

The Development plan reuses the Production-shaped set, except that the Development-only routes this host really
registers keep their read-only views in scope. Every exclusion in `.zap/reference-development-authenticated.yaml`, and
why:

| Pattern (under `http://localhost:8080`) | Reason |
|:---|:---|
| `/External/*` | Issues the challenge that redirects to an external identity provider |
| `/signin-*`, `/signout-*`, `/Saml2*` | Receive external provider callbacks and sign-out responses |
| `/Account/Logout*` | Would end the scan's session. POST-only |
| `/Account/Demo*` | Demo sign-in issues the session. The workflow signs in once before ZAP starts; ZAP never repeats it |
| `/api/v*/governance-evidence/notifications*` | Server-sent event stream that holds the connection open |
| `/api/v*/governed-operations/*` | Consequential and governed operations. POST-only. The read-only `/api/v1/governed-operations` description stays in scope |
| `/api/v*/acknowledgments*`, `/api/v*/capability-tokens*` | State-changing acknowledgment submission and capability-token issuance |
| `/governance-explorer/reset-database*` | Resets the demonstration database |
| `/api/v*/governance-load-demonstration*` | Load demonstration: start, cancel, and its event stream |
| `/api/v*/policy-simulator*` | Policy simulator. POST-only |
| `/api/v*/failure-scenarios/*` | Arming or running a failure scenario, clearing a delivery fault, and run reads. The read-only `/api/v1/failure-scenarios` list stays in scope |
| `/api/v*/decision-replay/decisions/*` | Replaying a persisted decision, and the per-decision reads beside it. The read-only `/api/v1/decision-replay/decisions` list stays in scope |

The pipeline inspector's read-only `/api/v1/pipeline-inspector/snapshot` is in scope in Development. The session has
no consequential-execution capability, so even a consequential route reached by mistake would be denied by the host's
own authorization; the exclusions mean the scanner never tries.

## Scan configuration

The plans use the ZAP Automation Framework and run the same jobs:

| Job | Purpose | Bound |
|:---|:---|:---|
| `passiveScan-config` | Passive rules scan in-scope traffic only, with no per-rule alert cap | - |
| `requestor` | Development: first the authentication check (`/governance-explorer` must answer `200`), then the passive-scan canary and the read-only seeds above. Production-shaped: the passive-scan canary, then health probes, public API routes (including the deprecated `v0.9` version), the challenged `/governance-explorer`, and error paths: an unknown route, a direct request for the error page, and a non-local `returnUrl` that the login page rejects with `400` | - |
| `spider` | Starts at `/governance-explorer` (Development) or `/` (Production-shaped) and discovers linked pages with GET requests. Forms are parsed but never submitted | 3 minutes, depth 5 |
| `passiveScan-wait` | Waits for passive analysis to finish | 3 minutes |
| `delay` | Lets the discovery requests' rate-limit window expire before the active scan. Development runs it again before the final session re-check | 65 seconds each |
| `activeScan` | Attacks the in-context URLs recorded above with the allowlisted rules below. See [Active scan](#active-scan) | 6 minutes, 2 per rule |
| `export` | Writes every URL in the session to `<plan>-urls.txt` for the scope guard | - |
| `report` | Writes `<plan>-report.json` and `.html` | - |

Each container run is bounded by `timeout 20m`, each scan step has a 21-minute `timeout-minutes` backstop, the
Development sign-in step has a 2-minute bound, and the job has a 70-minute bound. For the Production-shaped plan, ZAP
exit code `2` (plan warnings) is reported as a workflow warning. The Development plan sets `failOnWarning: true`, so
exit code `2` there means a warning, such as the authentication check, stopped the plan, and it fails the job. Any
other non-zero exit code, including a timeout, fails the job. Each scan step also keeps ZAP's output as `zap-output.log` in the artifact,
and fails the job unless the active scan ran to completion without an unrecognised rule ID, so a skipped or partial
active scan cannot pass as a plan warning on the Production-shaped host.

The Production-shaped scan and its posture assertions share one rate-limit partition (60 requests in a fixed
60-second window). A separate step, bounded at 2 minutes, therefore waits 60 seconds before the posture assertions, so
they are never answered with `429`. The wait is outside the scan step, so it never counts against the scan's bound. The
Development host has the same limit, because `appsettings.json` sets it for every environment, but it is removed
straight after its scan, so it needs no wait. Within each plan, the `delay` job lets the discovery window expire, and
the active scan's throttle keeps it below the host's limit (see [Active scan](#active-scan)). The requestor and spider
are not throttled, so some discovery requests are answered with `429`; that is the host's documented rate limiting, and
the reports show it.

### Active scan

The passive rollout (stages 1 to 5) proved the targets, the exclusions, the session check, the scope guard, and the
gate. Each plan then runs one bounded active scan, as issue #194 allows once those are proven:

* **Target.** The scan is bound to the plan's loopback context. It attacks only the in-context URLs that the requestor
  and the spider already recorded, all of them GET requests on `http://localhost:8080`, with their own method and
  without adding query parameters. Every [exclusion](#scope-boundary) still applies, so no excluded, streaming,
  state-changing, sign-in, or sign-out route is attacked. Anti-CSRF token handling is off, so the scanner never fetches
  and replays form tokens. Redirections the scanner follows are checked against the scan's scope, and any outside it
  are skipped.
* **Bounds.** At most 6 minutes in total and 2 minutes per rule, at low attack strength, with one thread. The
  hosts are limited to 60 requests per 60 seconds, so each scan sends at most one request every 1.1 seconds. The first
  run throttled the Development scan to four per second on the belief that Development allowed 300. About three in four
  of its requests were answered with `429`, and rule 40018 reported a false SQL injection on a parameter the explorer
  ignores, because a rate-limited comparison response differed from the original. Every attack request carries
  ZAP's `X-ZAP-Scan-ID` header with the rule ID, so the host's logs can attribute it.
* **Rules.** The policy is an allowlist: every rule is off unless it is listed in the plan, at a medium alert threshold.
  `RepositoryControlsTests` pins the list, and it is the same in both plans:

  | Rule | Name |
  |:---|:---|
  | 0 | Directory Browsing |
  | 6 | Path Traversal |
  | 10045 | Source Code Disclosure - /WEB-INF Folder |
  | 20019 | External Redirect |
  | 30001, 30002 | Buffer Overflow, Format String Error |
  | 40003 | CRLF Injection |
  | 40008 | Parameter Tampering |
  | 40009 | Server Side Include |
  | 40012 | Cross Site Scripting (Reflected) |
  | 40018 | SQL Injection |
  | 40028, 40029, 40032, 40034 | ELMAH, Trace.axd, .htaccess, and .env information leaks |
  | 90019 | Server Side Code Injection |
  | 90020 | Remote OS Command Injection |
  | 90024 | Generic Padding Oracle |
  | 90035 | Server Side Template Injection |

* **Rules kept off,** and pinned off by the same test:

  | Rule | Why |
  |:---|:---|
  | 40043 Log4Shell, 40046 SSRF, 40047 Text4Shell, 90023 XXE, 40031 Out-of-band XSS | Out-of-band rules. Their payloads make the target, and ZAP's polling, contact an external callback service |
  | 7 Remote File Inclusion | Its payloads point the target at public sites |
  | 90028 Insecure HTTP Method, 10058 GET for POST | They send other HTTP methods than the recorded GET, which could change state |
  | 40014, 40016, 40017 Persistent XSS | They store payloads and read them back |
  | 40019 to 40022, 40024, 40027 database-specific SQL injection, 90036, 90037 | Time-based or blind variants, which spend the time bound on sleeps |

  Rules not listed in either table, such as backup-file and hidden-file discovery, are off as well. Rule 90025
  (Expression Language Injection) is not part of the pinned ZAP image, so it cannot be listed: the plan would stop on
  an unrecognised rule ID. Enabling one is a
  reviewed change to the plan, the test, and this table.
* **Session.** In Development, every attack request carries the same session as the rest of the plan. After the
  reports are written and a second 65-second delay lets the rate-limit window expire, a last requestor job checks
  again that `/governance-explorer` answers `200`. A lost or expired session is a plan warning, which fails the job, so
  an active scan that ran as anonymous cannot pass unnoticed. The reports are kept for triage.
* **Results.** Active-scan alerts join the same report, so the scope guard, the canary, the session-leak check, the
  baseline dispositions, and the Medium and High [alert gate](#alert-gate) apply to them unchanged. A rule or scan that
  reaches its time bound stops early without failing the job; the report covers what was scanned.

The image is the official ZAP stable image, `ghcr.io/zaproxy/zaproxy`, pinned by immutable digest in the `ZAP_IMAGE`
variable at the top of `ci.yml`, with a trailing comment recording the matching version. It is the same digest the NCAT
pilot uses. When updating it, resolve the new `stable` digest and update the digest and the comment together.

### Passive-scan canary

A report with no alerts is only meaningful if the passive scanner actually analyzed the traffic. Each requestor
therefore requests a URL with a synthetic `password` parameter: `/governance-explorer?password=zap-passive-canary` in
Development, an authenticated page, and `/Account/Login?password=zap-passive-canary` on the Production-shaped host. The
pages ignore the parameter, but ZAP rule 10024 (*Information Disclosure - Sensitive Information in URL*) always flags
it. The summary script **fails the job if rule 10024 raised no alert on that URL**. The canary appears in each report as
an Informational alert. Triage records it as an intentional fixture, not a finding.

## Results

The job publishes, for each phase:

* Two independent **job summaries**, headed `development-authenticated` and `production-unauthenticated`. Each leads
  with its target, overall verdict, threshold, and unsuppressed instance count, then reports scope and scanner checks
  separately. All four severity rows use instance counts, and rule detail includes explicit suppressed, unsuppressed,
  and scanner-check columns. Applied dispositions show their category and review evidence without exposing sign-in,
  antiforgery, query, cookie, payload, or response data.
* An artifact with the JSON and HTML reports, the URL list, and the summary:
  **`dast-reference-development-authenticated`** and **`dast-reference-production-unauthenticated`**. Each is kept
  for 7 days. The Production-shaped artifact is uploaded on both success and failure. The Development artifact is
  uploaded on any scan outcome, but only when the session-leak check below succeeds. When that check finds the session
  or cannot read it, it deletes the reports, and nothing is uploaded.

The job keeps `permissions: contents: read`. The scanner never creates or updates GitHub issues, and it never uploads
results to code scanning. The reports contain responses from disposable hosts only. The Production-shaped secrets and
the Development session are masked in the log and never uploaded. The
`Check OWASP ZAP DAST reports for the session (Development, authenticated)` step runs after every scan outcome,
including a failure, a timeout, or a cancellation. It force-removes the scanner container, then searches the
Development reports for every value of the session cookie. It fails closed in each of these cases:

* the scanner container is still present, or the containers cannot be listed;
* the session is unavailable or holds no value;
* a report cannot be read; or
* a report contains a session value.

In each case it deletes every report and fails the job. The Development reports are uploaded only when this check
succeeds.

## Cleanup

Each ZAP container runs with `--rm` and a fixed name, `reference-zap-development` or `reference-zap-production`.
These steps run with `always()`, after a successful, failed, timed-out, or cancelled scan:

* `Remove OWASP ZAP container and Development session` force-removes `reference-zap-development` and deletes
  `$RUNNER_TEMP/development-session`.
* `Remove containers and volumes` removes the Development containers and their volumes, including the demonstration
  database and the key ring that protects the session cookie.
* `Remove OWASP ZAP container` force-removes `reference-zap-production`.
* `Remove Production containers, volumes, and secrets` removes the Production-shaped containers, their volumes, and
  `$RUNNER_TEMP/production-secrets`.

## Local reproduction

Prerequisites: Docker on Linux (or Docker Desktop with host networking enabled), curl, and PowerShell 7. Run from the
repository root, with `RUNNER_TEMP` set to a scratch directory outside the repository. Never point either plan at
anything but a disposable local host.

```bash
ZAP_IMAGE="$(sed -n 's/^  ZAP_IMAGE: \([^ ]*\).*/\1/p' .github/workflows/ci.yml)"
```

### Development, authenticated

```bash
docker compose up --build --detach
curl --fail --retry 30 --retry-delay 2 --retry-all-errors http://localhost:8080/health/ready
```

Then run the `run:` script of the `Sign in with the Development demo identity` step in `ci.yml` with `bash`. It writes
`$RUNNER_TEMP/development-session/cookie-header` and fails unless the session is proven. Continue with:

```bash
mkdir -p ./artifacts/dast/development-authenticated && chmod 0777 ./artifacts/dast/development-authenticated
ZAP_AUTH_HEADER_VALUE="$(cat "$RUNNER_TEMP/development-session/cookie-header")" \
docker run --rm --network host \
  --env ZAP_AUTH_HEADER=Cookie --env ZAP_AUTH_HEADER_SITE=localhost --env ZAP_AUTH_HEADER_VALUE \
  --volume "$PWD/.zap:/zap/plans:ro" \
  --volume "$PWD/artifacts/dast/development-authenticated:/zap/wrk:rw" \
  "$ZAP_IMAGE" zap.sh -cmd -silent -host 127.0.0.1 -port 8090 \
  -autorun /zap/plans/reference-development-authenticated.yaml

pwsh ./scripts/Write-ZapDastSummary.ps1 \
  -ReportPath ./artifacts/dast/development-authenticated/reference-development-authenticated-report.json \
  -UrlListPath ./artifacts/dast/development-authenticated/reference-development-authenticated-urls.txt \
  -CanaryUrl 'http://localhost:8080/governance-explorer?password=zap-passive-canary' \
  -SuppressionsPath ./.zap/alert-suppressions.json -Environment development-authenticated \
  -FailOnRisk Medium

docker compose down --volumes
rm -rf "$RUNNER_TEMP/development-session"
```

### Production-shaped, unauthenticated

Create the throwaway secrets exactly as the `Prepare test-only Production secrets` step in `ci.yml` does. Then:

```bash
compose=(docker compose --env-file "$RUNNER_TEMP/production-secrets/production.env" \
  -f docker-compose.yml -f docker-compose.production.yml)
"${compose[@]}" up --build --detach
curl --fail --retry 30 --retry-delay 2 --retry-all-errors http://localhost:8080/health/ready

mkdir -p ./artifacts/dast/production-unauthenticated && chmod 0777 ./artifacts/dast/production-unauthenticated
docker run --rm --network host \
  --volume "$PWD/.zap:/zap/plans:ro" \
  --volume "$PWD/artifacts/dast/production-unauthenticated:/zap/wrk:rw" \
  "$ZAP_IMAGE" zap.sh -cmd -silent -host 127.0.0.1 -port 8090 \
  -autorun /zap/plans/reference-production-unauthenticated.yaml

pwsh ./scripts/Write-ZapDastSummary.ps1 \
  -ReportPath ./artifacts/dast/production-unauthenticated/reference-production-unauthenticated-report.json \
  -UrlListPath ./artifacts/dast/production-unauthenticated/reference-production-unauthenticated-urls.txt \
  -CanaryUrl 'http://localhost:8080/Account/Login?password=zap-passive-canary' \
  -SuppressionsPath ./.zap/alert-suppressions.json -Environment production-unauthenticated \
  -FailOnRisk Medium

"${compose[@]}" down --volumes
rm -rf "$RUNNER_TEMP/production-secrets"
```

Run `./scripts/Write-ZapDastSummary.ps1 -SelfTest` after changing the summary, scope-guard, canary, gate, or
suppression logic, or `.zap/alert-suppressions.json`. The self-test also loads the checked-in dispositions. CI runs it
in the `Build and test` job, so a regression or an invalid disposition fails CI even if no scan runs.

To triage a CI run without Docker, download its reports into an empty scratch directory and run the summary script
against them with the same arguments as above:

```bash
gh run download <run-id> --repo AsiBackbone/ReferenceApplication --pattern 'dast-*' --dir "$SCRATCH/dast"
```

Treat downloaded reports as untrusted data: they contain responses from the scanned host.

## Alert triage

Classify every alert in the reports into exactly one category:

| Category | Meaning | Action |
|:---|:---|:---|
| Defect | The host behaves insecurely | Fix it with a test through the normal issue and PR process. Report anything exploitable privately under `SECURITY.md` instead of in a public issue |
| Acceptable platform behavior | Intended ASP.NET Core or application behavior that the rule does not account for | Record a narrow suppression (stage 3) |
| Scanner limitation | A false positive or a rule that cannot judge this response correctly | Record a narrow suppression (stage 3) |
| Out of scope | The finding concerns something the scan does not assure, such as an excluded route or a Development-only demonstration feature | Document it. Do not widen the scan to chase it |

Triage Development findings with the host in mind: some behavior, such as the demo identity and the demonstration
features, exists only in Development and never ships in the Production-shaped host.

The passive-scan canary is an intentional fixture, not a finding. It is never triaged and can never be suppressed.

### Alert gate

Both summary steps run `Write-ZapDastSummary.ps1` with `-FailOnRisk 'Medium'`. The step fails when any Medium or High
alert has an instance that no in-force disposition for that scan covers. The job summary marks the gate as failed and
lists each failing alert, and the reports are still uploaded for triage.

The gate catches new alerts, not only those that differ from a previous run: there is no stored baseline other than
`.zap/alert-suppressions.json`. When it fails:

1. Download the artifact and triage each failing alert with the table above.
2. Fix a defect in the application, with a test.
3. For acceptable platform behavior or a scanner limitation, add a narrow disposition and have a maintainer review
   it. See [Adding or changing a disposition](#adding-or-changing-a-disposition).

Never widen an exclusion or lower the threshold to make the gate pass. A disposition past its review-by date stops
suppressing anything, so an expired Medium or High disposition fails the gate until it is renewed or removed.

A gate failure in the Development phase stops the job before the Production-shaped phase, as any failed Development
step does. A gate failure in the Production-shaped phase skips the posture assertions that follow. The cleanup steps
run in both cases.

### Baseline dispositions

`.zap/alert-suppressions.json` records the reviewed baseline: alerts that triage classified as acceptable platform
behavior or a scanner limitation. Both CI summary steps apply it with `-SuppressionsPath` and their own `-Environment`.
A suppressed instance is still in the reports and the job summary, counted as suppressed, so it stays visible. The
format follows the [NCAT pilot](https://github.com/AsiBackbone/NetCoreApplicationTemplate/pull/770) and adds an
environment, a disposition, and a review-by date:

```json
{
  "suppressions": [
    {
      "pluginId": "10112",
      "environment": "development-authenticated",
      "urlPattern": "^http://localhost:8080/governance-explorer$",
      "disposition": "acceptable-platform-behavior",
      "rationale": "Why the alert is not a defect here, with the CI runs that show it.",
      "summaryRationale": "framework-antiforgery-metadata",
      "owner": "@cdcavell",
      "reviewBy": "2027-05-31",
      "reviewCondition": "When to remove or re-review the entry.",
      "summaryReviewTrigger": "antiforgery-context-changes"
    }
  ]
}
```

The first ten fields are required. The last three are optional fail-closed scanner conditions:

| Field | Rule |
|:---|:---|
| `pluginId` | One numeric ZAP rule ID. A rule is never suppressed globally |
| `environment` | `production-unauthenticated` or `development-authenticated`. An entry applies to that scan only |
| `urlPattern` | A regular expression anchored with `^` and `$`, starting with the literal `http://localhost:8080/` and one literal path. Only a query part after `\?` may use regular-expression syntax. Alternation (`\|`), catch-alls, and patterns that match unrelated paths are rejected |
| `disposition` | `acceptable-platform-behavior` or `scanner-limitation`, from the triage table above. Defects are fixed, not suppressed |
| `rationale` | Why the alert is not a defect on that URL, with the evidence (CI run IDs) |
| `summaryRationale` | An allowlisted rationale code resolved by the script to fixed, output-safe summary text |
| `owner` | A code owner from `.github/CODEOWNERS`, accountable for the review |
| `reviewBy` | A `yyyy-MM-dd` date. After it, the entry suppresses nothing and the summary lists it until it is renewed or removed |
| `reviewCondition` | What would make the entry obsolete or require a new review |
| `summaryReviewTrigger` | An allowlisted review-trigger code resolved by the script to fixed, output-safe summary text |
| `parameter` | Exact traditional-JSON instance `param` value required for a match |
| `confidence` | Friendly name for the alert-level numeric confidence: `0` False Positive, `1` Low, `2` Medium, `3` High, or `4` Confirmed |
| `evidenceCondition` | Only `empty` is supported: instance `evidence` must be present, a string, and empty |

No entry may match either canary URL, for any rule. The summary script rejects the whole file if one does, and never
counts an instance on the canary URL as suppressed even if a pattern slipped through. The script also rejects a file
with a missing, empty, or malformed field. `RepositoryControlsTests` pins the same rules, so an invalid entry fails the
build before any scan runs. Missing scanner fields, unknown or stronger confidence, a different parameter, or new
evidence cannot establish a conditional match and leave the instance unsuppressed.

The detailed `rationale` and `reviewCondition` remain review evidence in the repository, but the CI summary never
renders those free-form values. It renders only the script-owned text selected by `summaryRationale` and
`summaryReviewTrigger`; unknown codes fail the load. This prevents credentials, cookies, payloads, query values, or
response evidence accidentally placed in narrative review text from reaching the job summary.

Environment selection happens before matching. In particular, the Development rule 10112 governance-explorer
disposition is neither applied nor reported as unused in the Production-shaped evaluation; repository-control and
self-test fixtures pin that separation. Only rule 10024 on the exact designated canary is labeled a scanner check, and
it remains in the Informational totals. Other occurrences are ordinary findings.

The baseline recorded from the stage 1 and stage 2 runs on `main` (runs 46189217263, 46190933894, and 46192101171, plus
the three stage 1 pull-request runs) is:

| Scan | Rule | URL | Decision |
|:---|:---|:---|:---|
| Both | 10024 Sensitive Information in URL | The canary URL | Intentional fixture. Never suppressed |
| Production-shaped | None other | | No other alert. The security headers, cookies, and redirects raised nothing |
| Development | 10112 Session Management Response Identified | `/governance-explorer`, `/Account/Login` | Acceptable platform behavior: the ASP.NET Core antiforgery cookie, not a session identifier. Suppressed |
| Development | 10112 Session Management Response Identified | The canary URL | Same cookie. Left unsuppressed, because nothing on a canary URL is suppressed |
| Development | 10024 Sensitive Information in URL | `/governance-explorer?…&password=zap-passive-canary…` | Scanner limitation: the spider copies the canary query into GET requests built from the explorer's script-driven forms, which the explorer ignores. Suppressed for the literal canary value only |
| Development | 10027 Suspicious Comments | `/js/governance-explorer.js` | False positive on the word "query" in a code comment. Fixed by rewording the comment, not suppressed |

All of these alerts are Informational. Neither passive scan raised a Low, Medium, or High alert.

The first active-scan runs (46208045668 for Development, 46210502254 for the Production-shaped host) added one alert:

| Scan | Rule | URL | Decision |
|:---|:---|:---|:---|
| Both | 6 Path Traversal (High, Low confidence) | `/Account/Login?returnUrl=%2FLogin` (Development), `/Account/Login?ReturnUrl=%2FLogin` (Production-shaped, from the challenge redirect) | Scanner limitation. The rule tried the URL's own file name as `returnUrl` on the seeded non-local return URL. `AccountController.Login` only validates `returnUrl` with `Url.IsLocalUrl`, answering `400` for the non-local seed and `200` for a local path, and never reads a file from it. The rule read that validation difference as file inclusion. Suppressed for each exact URL in its own scan only |

The rule 6 entries additionally require their environment's exact parameter spelling, Low confidence, and a present
empty evidence field. A passing environment summary can therefore show `High | 1 | 1 | 0`; a second unmatched High
instance renders `High | 2 | 1 | 1`, reports one unsuppressed instance at the Medium threshold, and fails. A no-alert
report renders zero for all four severities but still fails when its scanner check is missing.

Passing summary excerpt:

```text
OWASP ZAP DAST gate: development-authenticated
Overall gate verdict: PASSED
Configured threshold: Medium
Unsuppressed instances at or above threshold: 0
Scope guard: PASSED
Scanner check: DETECTED
High | 1 | 1 | 0
Medium | 0 | 0 | 0
Low | 0 | 0 | 0
Informational | 9 | 7 | 2
```

Failing summary excerpt for a second unmatched High instance:

```text
OWASP ZAP DAST gate: development-authenticated
Overall gate verdict: FAILED
Configured threshold: Medium
Unsuppressed instances at or above threshold: 1
Scope guard: PASSED
Scanner check: DETECTED
High | 2 | 1 | 1
Medium | 0 | 0 | 0
Low | 0 | 0 | 0
Informational | 9 | 7 | 2
```

#### Adding or changing a disposition

1. Download the reports of at least two recent runs and confirm that the alert is stable, on the same rule and URL.
2. Classify it with the triage table. Fix defects instead of suppressing them.
3. Add one entry per rule, environment, and URL, with the narrowest pattern that covers the observed instances. Quote
   the run IDs in the rationale. Set `reviewBy` no more than six months ahead.
4. Run `./scripts/Write-ZapDastSummary.ps1 -SelfTest`, the summary script against the downloaded reports, and the
   `RepositoryControlsTests`.
5. List the entry and its evidence in the pull request. A maintainer reviews and approves each disposition. An agent
   may propose dispositions but never approves them.

#### Reviewing dispositions

The job summary lists dispositions that matched nothing (`unused`) and those past their review-by date. Remove an
unused entry once its review condition is met. For an expired entry, check the latest reports: renew `reviewBy` with
updated evidence, or remove the entry. Re-review an entry whenever the page, cookie, or form it covers changes.

## Controlled regression

Rollout stage 4 proved that the scans detect a new insecure response and that the alert gate fails on it.
The evidence comes from CI runs on throwaway branches cut from the stage 3 branch. The branches were deleted afterwards
and never opened as pull requests, and nothing from them was merged.

The insecure response was a configuration change only. The Production-shaped host was given
`ReferenceApplication__SecurityHeaders__Enabled: "false"` in `docker-compose.production.yml`, which binds to
`ReferenceApplication:SecurityHeaders:Enabled` (`ApplicationSecurityHeadersOptions.SectionName`). A temporary step
confirmed it took effect before the scan: `/Account/Login` answered without `Content-Security-Policy`,
`X-Frame-Options`, or `X-Content-Type-Options`. The Development host was unchanged and served as the control.

| Path | Run | Result |
|:---|:---|:---|
| Normal baseline (stage 3) | [46194451611](https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46194451611) | Production-shaped: 1 instance, the canary. Development: 9 instances, 7 suppressed, 2 unsuppressed, all Informational. `-FailOnRisk Medium` against both reports **passes** |
| Security headers off in the Production-shaped host | [46195358284](https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46195358284) | Report-only job succeeded. Production-shaped summary: 14 instances, **0 suppressed, 14 unsuppressed**: Medium 10038 CSP Header Not Set (5), Medium 10020 Missing Anti-clickjacking Header (4), Low 10021 X-Content-Type-Options Header Missing (4), and the canary. Canary detected, scope guard passed. `-FailOnRisk Medium` with the dispositions **fails on exactly Medium 10038 and 10020**. The unchanged Development report still passes |
| Timeout: Production-shaped ZAP bound cut to 3 seconds | [46195832234](https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46195832234) | `ZAP exited with code 124 after 4 seconds` and the "exceeded its bound" error annotation failed the job. The summary step failed because no report was written, and the artifact held only the summary. The ZAP container, the Production-shaped containers, the three volumes and the network were removed, and `$RUNNER_TEMP/production-secrets` was deleted |
| Cancellation during the Development ZAP step | [46195423539](https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46195423539) | ZAP step `cancelled`. Every `always()` cleanup step ran: the ZAP container, the Development containers, the three Compose volumes and the network were removed, and neither `$RUNNER_TEMP/development-session` nor `$RUNNER_TEMP/production-secrets` remained |
| Cancellation during the Development ZAP step, after the leak-check fix | [46198529126](https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46198529126) | ZAP step `cancelled`. The session-leak check step still ran and reported no session cookie, and only then did the upload run. The cancellation arrived before ZAP wrote its reports, so the artifact held only the summary. Cleanup ran as before |

A first timeout attempt with a 20 second bound
([46195420991](https://github.com/AsiBackbone/ReferenceApplication/actions/runs/46195420991)) did not exercise the
path: the Production-shaped scan finished in 14 seconds. It still confirmed the cleanup after a successful run.

The cancellation run also showed a gap, which is now closed. The cancellation arrived after ZAP had written its reports
but before the session-leak check, which then ran at the end of the scan step. The `always()` upload step still
published the Development reports. They held no session cookie, only the antiforgery cookie name, but they were
published without that check. The leak check now has its own `always()` step between the scan and the upload, and the
upload runs only when that step succeeds (see [Results](#results)).

The regression is kept permanently in `./scripts/Write-ZapDastSummary.ps1 -SelfTest`, which CI runs in the `Build and
test` job. Its fixture carries the rule IDs, risks, and instance URLs of run 46195358284 and applies the checked-in
dispositions for `production-unauthenticated`. It asserts that the Medium gate fails on exactly 10020 (4 instances)
and 10038 (5 instances), that no disposition suppresses them, that the canary and scope guard still pass, and that the
same report without the header alerts passes. `RepositoryControlsTests` asserts that no scanned host overrides
`SecurityHeaders` and that the shipped defaults keep the headers on.

To repeat the regression locally without editing a tracked file, write the override to a third Compose file in the
scratch directory:

```bash
cat > "$RUNNER_TEMP/docker-compose.regression.yml" <<'YAML'
services:
  referenceapplication.web:
    environment:
      ReferenceApplication__SecurityHeaders__Enabled: "false"
YAML
```

Follow [Production-shaped, unauthenticated](#production-shaped-unauthenticated) with
`-f "$RUNNER_TEMP/docker-compose.regression.yml"` added after `-f docker-compose.production.yml` in `compose`, and add
`-FailOnRisk Medium` to the summary command. The script must exit non-zero and list 10038 and 10020 under "Alerts
failing the gate". Then tear the host down with the same `compose` command and delete the override file. To repeat it
in CI, push a throwaway branch that adds the override to `docker-compose.production.yml`, never to be merged, and run
`gh workflow run ci.yml --ref <branch>`. Download the `dast-*` artifacts as described
under [Local reproduction](#local-reproduction), run the summary with `-FailOnRisk Medium`, then delete the branch.

## Rollout

1. **Production-shaped, unauthenticated, report-only (done).** Bounded spider and passive analysis, reports, job
   summary, anonymous-challenge check, scope guard, and passive-scan canary.
2. **Development, authenticated, report-only (done).** `.zap/reference-development-authenticated.yaml` scans the
   Development host on the job's own disposable volumes, with a synthetic demo session created at runtime, masked,
   never committed, and proven on `/governance-explorer` before crawling. A failed sign-in or session check fails the
   job instead of scanning as anonymous.
3. **Human review and narrow baseline dispositions (done).** `.zap/alert-suppressions.json` holds the rule-, URL-,
   and environment-scoped dispositions described under [Baseline dispositions](#baseline-dispositions). Both scans
   apply them and report suppressed and unsuppressed instances separately.
4. **Controlled regression (done).** A test-only insecure response on a throwaway branch proved that the scan reports
   new Medium alerts as unsuppressed and that the stage 5 gate fails on exactly those alerts. The insecure response was
   removed and the regression is kept as a self-test fixture. See [Controlled regression](#controlled-regression).
5. **Enforcement (done).** Both summary steps pass `-FailOnRisk 'Medium'`, so any Medium or High alert with an
   instance that no disposition covers fails CI. Low and Informational alerts stay report-only. See
   [Alert gate](#alert-gate).

All five stages are done. After them, a time-bounded active scan with an allowlisted rule set was added to both
plans, as issue #194 allows once the targets and exclusions are proven. See [Active scan](#active-scan). Issue #194
states that DAST is not a security certification, and the limits below still apply.

## Limits of the assurance

These scans support a narrow claim: a ZAP spider, passive analysis, and a time-bounded, low-strength active scan with
an allowlisted rule set, of the signed-in Development CI host and the unauthenticated Production-shaped CI host, on
loopback, found the reported alerts. They do not show that the
application, or any deployment built from it, is secure.

In particular, the scans do not cover:

* identities other than the one demo session (administrator role, no consequential-execution capability), so they do
  not show that authorization rules hold for other roles or claims;
* the excluded routes listed above, including every state-changing and streaming route;
* active attacks beyond the allowlisted rules, at higher strength, on parameters the spider did not record, or past
  the time bound, including every out-of-band and time-based rule;
* TLS, the ingress proxy, real identity providers, or hosting infrastructure; or
* AsiBackbone governance decisions, business rules, and abuse cases, which need authorization tests, threat modeling,
  and manual review.

DAST complements rather than replaces those, code review, dependency and container scanning, and the repository
[security policy](https://github.com/AsiBackbone/ReferenceApplication/blob/main/SECURITY.md).
