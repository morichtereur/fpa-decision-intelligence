# ADR 0001 — Azure Container Apps for the API

**Status:** Accepted · 2026-12

## Context

The API is a FastAPI process that computes forecasts, a Monte Carlo and the
materiality ranking per client on first use and then serves them from memory.
The cache is the reason the original deployment used a long-lived web service
on Render rather than serverless functions: functions would recompute the
Monte Carlo on every invocation.

Traffic is a portfolio demo: long idle periods, then a burst of a few dozen
requests while someone clicks through the cockpit. Render's free tier sleeps
after inactivity and takes around 30 seconds to wake.

Requirements: a container (so the same artefact runs locally, in CI and in
production), HTTPS, health probes, infrastructure as code, and close to zero
cost while idle.

## Options

| Option | Fits the cache | Idle cost | Notes |
|---|---|---|---|
| **Container Apps (consumption)** | Yes — a replica lives until scaled in | Zero when scaled to zero | Revisions, probes and scale rules built in; KEDA underneath |
| App Service (Linux container) | Yes | Paid plan runs 24/7; free tier has no always-on and tight quotas | Mature, but billed for the plan, not the use |
| Azure Functions | No — cache lost between invocations | Zero | Would force a redesign around an external cache |
| AKS | Yes | Control plane free, but nodes run 24/7 | Cluster operations for one container is the wrong trade |

## Decision

Azure Container Apps on the consumption plan, one container, `minReplicas`
as a parameter defaulting to **0**.

## Consequences

- With scale to zero, the first request after an idle period starts a
  replica (a few seconds) and then computes the cache. Subsequent requests are
  served from memory until the replica scales in. This is still much faster
  than the Render free tier's wake-up, and costs nothing while idle.
- For a live demo, set `minReplicas = 1` for the day. One warm replica for a
  whole month exceeds the free grant, so it is not the default.
- Each replica holds its own cache. With `maxReplicas = 2` a burst can compute
  it twice — accepted, because the computation is deterministic and an
  external cache (Redis) would cost more than the duplicated CPU.
- uvicorn runs a single worker per container for the same reason; scale is
  horizontal through replicas.
- Moving to App Service later is a change to `infra/main.bicep` only — the
  image is unchanged.
