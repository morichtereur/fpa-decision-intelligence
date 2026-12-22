# Deployment architecture

How the accelerator is built, shipped and run. The *application* architecture —
client packs, the deterministic model, materiality, the commentary guardrail —
is in the [README](../README.md#architecture). This document covers what
happens between a commit and a running service.

## The shape

```mermaid
flowchart LR
    subgraph GH["GitHub"]
        C["Commit to main"] --> T["Tests workflow<br/>pytest · web · container smoke test · Bicep lint"]
        T -->|passed| B["Deploy workflow<br/>build image, tag = commit"]
        B --> R[("GHCR<br/>api:commit-sha")]
    end

    B -. "OIDC token, no stored secret" .-> AAD["Entra ID<br/>federated credential"]
    AAD -. "RG-scoped access token" .-> ARM

    subgraph AZ["Azure resource group"]
        ARM["Bicep deployment<br/>infra/main.bicep"] --> CA
        subgraph CAE["Container Apps environment"]
            CA["Container App: API<br/>0–2 replicas, scale to zero"]
        end
        MI["Managed identity"] --> KV["Key Vault<br/>anthropic-api-key"]
        CA --- MI
        CA -- "stdout JSON logs" --> LA["Log Analytics"]
        CA -- "OpenTelemetry traces" --> AI["Application Insights"]
        AI --> LA
    end

    R -- "pull by tag" --> CA
    U["Browser"] --> V["Vercel<br/>Next.js cockpit"]
    V -- "HTTPS, CORS-allowed" --> CA
    CA -. "live commentary only" .-> LLM["LLM provider"]
```

## What runs where

| Concern | Choice | Why (detail in the ADR) |
|---|---|---|
| API compute | Azure Container Apps, consumption plan | Long-lived process for the in-memory cache, scale to zero when idle — [ADR 0001](adr/0001-container-apps-for-the-api.md) |
| Image registry | GitHub Container Registry | Free, sits next to the code, no registry credential in Azure — [ADR 0002](adr/0002-ghcr-over-acr.md) |
| Pipeline → cloud auth | OIDC federated credential | No long-lived secret anywhere — [ADR 0003](adr/0003-no-stored-cloud-credentials.md) |
| LLM key | Key Vault reference via managed identity | The value never passes through Bicep, the pipeline or the app's config — [ADR 0003](adr/0003-no-stored-cloud-credentials.md) |
| Frontend | Vercel (unchanged) | Next.js on its native platform; nothing to gain by moving it |
| Infrastructure | Bicep, one template | Every resource reproducible from the repository — [infra/main.bicep](../infra/main.bicep) |
| Logs | JSON to stdout → Log Analytics | Works on every host with no agent; queryable with KQL |
| Traces | OpenTelemetry → Application Insights | Only path with a third-party dependency (the LLM call) is visible end to end |

## The pipeline

1. **Every push** runs `Tests`: the Python suite, the web lint/test/build/typecheck,
   a build of the API image that is then *started* and probed on the routes that
   need the client packs, a build of the web image, and a Bicep lint/compile.
   A Dockerfile or template that only gets exercised on `main` breaks where
   nobody is looking.
2. **On `main`, after `Tests` passes**, `Deploy` builds the image from exactly the
   tested commit and pushes it to GHCR tagged with the short SHA.
3. If the Azure variables are set, it then logs in with OIDC and runs the Bicep
   deployment with `image=<that tag>`. The deployment is idempotent: unchanged
   resources are left alone, and a changed image creates a new revision.
4. A **smoke test** hits the deployed URL — health, then two real forecast
   routes, one per client — allowing for a cold start. A revision Azure accepts
   but that cannot serve a forecast fails the run.

Rollback is redeploying an earlier tag:

```bash
az containerapp update -g rg-fpa-di -n ca-fpa-di-api \
  --image ghcr.io/morichtereur/fpa-decision-intelligence-api:<earlier-sha>
```

`:latest` is pushed for convenience but never deployed. A deployment must name
exactly one build.

## Security posture

- **No stored cloud credentials.** The pipeline holds three non-secret IDs.
  The federated credential trusts only this repository's `production`
  environment, and the service principal's rights stop at one resource group.
- **Secrets by reference.** The Container App stores a Key Vault *URI*, resolved
  at revision start by its managed identity, which holds `Key Vault Secrets User`
  on that vault only. Live commentary is off unless explicitly enabled, because
  the endpoint is public and every call costs money.
- **Least-privilege container.** Non-root user, no compiler or test code in the
  runtime image, only the data the API reads.
- **HTTPS only** at the ingress (`allowInsecure: false`); TLS is terminated by
  the platform and uvicorn trusts its forwarded headers.
- **CORS** is an explicit allow-list plus a regex scoped to this project's
  Vercel preview subdomains.
- **Request IDs** are validated before being echoed into logs or headers, so a
  caller cannot inject log lines or split headers.

What is deliberately *not* here: a private VNet, a WAF, and a custom domain.
For a public demo with no customer data and no write endpoints they add cost
and moving parts without reducing a real risk. They are the first three items
if the same template ever hosted client data.

## Cost

Container Apps on the consumption plan is billed per second of replica time,
and a subscription gets a monthly free grant of 180,000 vCPU-seconds,
360,000 GiB-seconds and 2 million requests. No compute is billed while a
revision is scaled to zero.

At 0.5 vCPU and 1 GiB per replica, the grant covers about **100 hours of
active replica time a month** — far more than a portfolio demo uses, so with
`minReplicas = 0` compute is effectively free. Keeping one replica warm
(`minReplicas = 1`) runs the whole month and exceeds the grant, at the
reduced idle rate when no requests arrive; switch it on for the day of a live
demo rather than permanently.

The remaining resources cost cents at this volume: Log Analytics bills per GB
ingested (the health probe is not logged, to keep that low), Key Vault per
10,000 operations, Application Insights through the same workspace. GHCR is
free for a public image. Check the
[Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/)
for current rates in your region.

## Operating it

Request latency by route, last 24 hours (Log Analytics → Logs):

```kusto
ContainerAppConsoleLogs_CL
| where ContainerAppName_s == "ca-fpa-di-api"
| extend j = parse_json(Log_s)
| where j.msg == "request"
| summarize requests = count(),
            p50_ms = percentile(todouble(j.duration_ms), 50),
            p95_ms = percentile(todouble(j.duration_ms), 95),
            errors = countif(toint(j.status) >= 500)
          by path = tostring(j.path)
| order by requests desc
```

Every response carries an `X-Request-ID` header. A user reporting a problem
can quote it, and the same id is on the log line:

```kusto
ContainerAppConsoleLogs_CL
| where Log_s has "<request-id>"
```
