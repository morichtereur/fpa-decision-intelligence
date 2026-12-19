# ADR 0003 — No stored cloud credentials

**Status:** Accepted · 2026-12

## Context

Two secrets are involved in running the API on Azure:

1. The pipeline's right to deploy into the subscription.
2. The LLM provider key behind `/api/commentary/live`.

The conventional setup puts both in GitHub repository secrets: a service
principal's client secret, and the API key passed into the deployment as a
parameter. Both are long-lived, both have to be rotated by hand, and the API
key would then travel through the pipeline, the deployment history and the
Container App's configuration.

## Decision

**Pipeline → Azure: OIDC workload identity federation.** An Entra ID app
registration trusts tokens that GitHub issues for this repository's
`production` environment only. Each run exchanges its short-lived token for an
Azure access token. The repository stores three IDs, none of which is secret.
The service principal is scoped to one resource group.

**App → LLM key: Key Vault reference.** The key is written to Key Vault once,
by a person. The Container App holds only the secret's URI and resolves it at
revision start through a user-assigned managed identity with
`Key Vault Secrets User` on that vault. The key never appears in Bicep, in a
deployment parameter, in the pipeline or in GitHub.

## Consequences

- Nothing to rotate in GitHub; nothing usable leaks if the repository's
  variables are exposed.
- A fork or a pull-request run cannot deploy: the federated credential's
  subject names the `production` environment of this repository.
- The service principal needs `Role Based Access Control Administrator` on the
  resource group in addition to `Contributor`, because the template grants the
  app's identity access to the vault. That right can be narrowed with an ABAC
  condition to assigning only `Key Vault Secrets User`.
- A user-assigned identity (not system-assigned) is used so the role exists
  before the app's first revision reads the secret; with a system identity the
  first revision races the role assignment.
- Rotating the LLM key is `az keyvault secret set` followed by a new revision —
  no code or pipeline change.
