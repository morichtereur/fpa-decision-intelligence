# ADR 0002 — GitHub Container Registry, not Azure Container Registry

**Status:** Accepted · 2026-12

## Context

The pipeline builds one image per commit, and Container Apps pulls it by tag.
The image contains only open-source code and the committed, public adidas
facts — nothing confidential.

## Options

- **Azure Container Registry (Basic).** Same cloud as the runtime, pull via
  managed identity, vulnerability scanning with Defender. A monthly fee whether
  or not anything is pushed, and the pipeline needs push rights in Azure.
- **GitHub Container Registry.** Free for public images, authenticated in the
  pipeline by the built-in `GITHUB_TOKEN`, and the package is linked to the
  repository that built it.

## Decision

GHCR, with the package set to public.

## Consequences

- No registry credential is configured in Azure at all: a public image needs
  none. One fewer secret, one fewer role assignment.
- The pipeline's push credential is GitHub's per-run token, which expires with
  the run.
- If the image ever contained client data or proprietary code, this decision
  reverses: use ACR (or a private GHCR package with a pull credential in Key
  Vault) and pull with the app's managed identity. The template change is a
  `registries` block on the Container App.
