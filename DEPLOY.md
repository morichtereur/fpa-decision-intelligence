# Deploying

Two hosts: the Next.js frontend on Vercel, the FastAPI backend on Render. Each
side then runs on its platform's default path, with no custom build config on
either.

The API is a long-lived process rather than a serverless function on purpose.
Forecasts, the Monte Carlo and the materiality ranking are cached per client in
memory; functions would recompute them per invocation.

## 1. Backend — Render

1. New → **Blueprint**, point it at this repository. `render.yaml` is picked up
   automatically and creates `fpa-decision-intelligence-api`.
2. Wait for the first deploy, then note the assigned URL
   (`https://fpa-decision-intelligence-api.onrender.com`).
3. Check `GET /api/health` returns `{"status":"ok"}`.

The free tier sleeps after inactivity, so the first request after a quiet
period takes roughly 30 seconds. Worth knowing before a live demo — open the
API health check a minute before you present.

**No LLM key is set, deliberately.** Preset commentary is served from the
committed `data/commentary.json`, and `/api/commentary/live` returns a clear
503. The product is fully usable without it. If you do want live commentary,
set `ANTHROPIC_API_KEY` (or the `BEDROCK_*` pair) in the Render dashboard — and
only on a key with a spend cap, because the endpoint is public.

## 2. Frontend — Vercel

1. New Project → import this repository.
2. **Set the root directory to `web/`.**

   There is deliberately **no `vercel.json` at the repository root**. One used
   to live there from the single-host setup, routing every request to
   `api/index.py`. Even with the root directory set to `web/` and the Next.js
   build succeeding, Vercel applied that routing at runtime: every request —
   the home page, the 404, even `/favicon.ico` — was handed to a Python
   function that cannot import in that environment, and every page returned
   `FUNCTION_INVOCATION_FAILED`. The build looked perfect; only the runtime
   logs showed it. If you ever add a root `vercel.json` back, expect this.

   The framework is declared in `web/vercel.json`, so the preset should read
   **Next.js** on its own. That file holds nothing else: Vercel validates
   `vercel.json` against a strict schema and rejects unknown keys, including
   the `"//"` convention people use for comments. Anything explanatory about
   these files belongs here, not in them. If it says *Other*, the deploy will fail after a
   successful build with `No Output Directory named "public" found` — the
   build produced `.next` while Vercel was looking for a static site.
3. Add one environment variable, for all environments:

   ```
   NEXT_PUBLIC_API_BASE = https://fpa-decision-intelligence-api.onrender.com
   ```

   It is read at build time as well as runtime, so a change needs a redeploy.
4. Deploy, then note the assigned origin.

## 3. Close the CORS loop

The API rejects browser origins it does not know, so the frontend cannot talk
to it until its origin is allowed. In the Render dashboard set:

```
CORS_ORIGINS       = https://<your-vercel-origin>
CORS_ORIGIN_REGEX  = ^https://fpa-decision-intelligence-.*\.vercel\.app$
```

The regex covers Vercel's per-branch preview deployments, which each get their
own subdomain. Redeploy the API for the change to take.

## Live

- Site: https://fpa-decision-intelligence.vercel.app
- API:  https://fpa-decision-intelligence-api.onrender.com

Two settings caused every failure during the first deployment, and neither is
visible from a build log:

- **Root Directory must be `web`.** Left at the repository root, Vercel finds
  `api/index.py`, deploys the Python API as the whole project, and every page
  404s with `{"detail":"Not Found"}` — FastAPI answering for a site that was
  never built.
- **`NEXT_PUBLIC_API_BASE` must exist at build time and must NOT be marked
  Sensitive.** It is compiled into the bundle, so a missing or withheld value
  silently becomes `http://localhost:8000`, and every page reports the engine
  unreachable. Redeploy with the build cache **off** after changing it, or the
  old value survives.

## 4. Check it end to end

- `/` renders the decision brief with a euro figure, not a blank panel
- the model selector switches to Manufacturing and the drivers change
- `/evidence` shows the variance bridge for adidas and an explanation of its
  absence for Manufacturing
- `/planner` recalculates when a slider moves — this is the one that fails
  first if CORS is wrong, because it is the only page that POSTs

If the planner is inert and the console shows a request blocked before a
readable response, it is CORS, not the model.

## Azure: the API on Container Apps

An alternative backend host to Render, fully defined in
[`infra/main.bicep`](infra/main.bicep) and deployed by
[`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) on every green
`main`. Design and trade-offs: [docs/architecture.md](docs/architecture.md)
and the ADRs in [docs/adr/](docs/adr/). The frontend stays on Vercel; only
`NEXT_PUBLIC_API_BASE` changes.

Until the four repository variables in step 3 exist, the deploy job is skipped
and the pipeline only publishes the image. Nothing fails while Azure is not set
up.

### 1. Resource group and pipeline identity (once)

```bash
az login
SUB=$(az account show --query id -o tsv)
TENANT=$(az account show --query tenantId -o tsv)
RG=rg-fpa-di
REPO=morichtereur/fpa-decision-intelligence

az provider register --namespace Microsoft.App
az provider register --namespace Microsoft.OperationalInsights
az group create --name $RG --location westeurope
RG_ID=$(az group show --name $RG --query id -o tsv)

# App registration the pipeline signs in as — no client secret is created.
APP_ID=$(az ad app create --display-name gh-fpa-decision-intelligence --query appId -o tsv)
az ad sp create --id $APP_ID

# Trust GitHub's OIDC tokens for this repository's `production` environment only.
az ad app federated-credential create --id $APP_ID --parameters "{
  \"name\": \"github-production\",
  \"issuer\": \"https://token.actions.githubusercontent.com\",
  \"subject\": \"repo:$REPO:environment:production\",
  \"audiences\": [\"api://AzureADTokenExchange\"]
}"

# Rights stop at the resource group. RBAC Administrator is needed because the
# template grants the app's identity read access to the Key Vault (ADR 0003).
az role assignment create --assignee $APP_ID --role Contributor --scope $RG_ID
az role assignment create --assignee $APP_ID --role "Role Based Access Control Administrator" --scope $RG_ID

echo "AZURE_CLIENT_ID=$APP_ID  AZURE_TENANT_ID=$TENANT  AZURE_SUBSCRIPTION_ID=$SUB  AZURE_RESOURCE_GROUP=$RG"
```

### 2. Publish the image

Merge to `main`. The `Deploy` workflow builds
`ghcr.io/morichtereur/fpa-decision-intelligence-api:<sha>` and skips the
Azure job. Then, once: GitHub → your profile → **Packages** →
`fpa-decision-intelligence-api` → **Package settings** → change visibility to
**Public**. A public image needs no pull credential in Azure (ADR 0002).

### 3. Connect the repository

Repository → **Settings → Environments** → create `production` (optionally
with a required reviewer). Then **Settings → Secrets and variables → Actions →
Variables** and add the four values printed in step 1:

```
AZURE_CLIENT_ID   AZURE_TENANT_ID   AZURE_SUBSCRIPTION_ID   AZURE_RESOURCE_GROUP
```

They are variables, not secrets: none of them grants anything on its own.

### 4. Deploy

**Actions → Deploy → Run workflow.** From now on every green `main` deploys.
The run summary shows the URL, and the smoke test has already called
`/api/health` and both clients' `/api/outlook` against it.

Then point the frontend at it: in Vercel set
`NEXT_PUBLIC_API_BASE = https://<apiUrl from the run>`, redeploy with the build
cache off. The CORS defaults in `infra/main.bicepparam` already allow the
Vercel origin and its preview subdomains.

With `minReplicas = 0` the first request after a quiet period starts a replica
— a few seconds, not Render's thirty. For a live demo, set it to `1` in
`infra/main.bicepparam` for the day and push.

### 5. Live commentary (optional)

Off by default, because the endpoint is public and each call is billed. To
enable it, store the key in the vault — it never goes through the pipeline:

```bash
KV=$(az keyvault list -g $RG --query "[0].name" -o tsv)
ME=$(az ad signed-in-user show --query id -o tsv)
az role assignment create --assignee $ME --role "Key Vault Secrets Officer" \
  --scope $(az keyvault show -n $KV --query id -o tsv)
az keyvault secret set --vault-name $KV --name anthropic-api-key --value "<key with a spend cap>"
```

Then set `enableLiveCommentary = true` in `infra/main.bicepparam` and push.

### Rollback

Every image is tagged with its commit and kept. Redeploy an earlier one:

```bash
az containerapp update -g rg-fpa-di -n ca-fpa-di-api \
  --image ghcr.io/morichtereur/fpa-decision-intelligence-api:<earlier-sha>
```

### Tear down

```bash
az group delete --name rg-fpa-di --yes
az keyvault purge --name <vault name>   # soft delete keeps it 7 days otherwise
```

## Running the containers locally

```bash
docker compose up --build
```

Cockpit on http://localhost:3000, API docs on http://localhost:8000/docs. The
API image is the one that ships to Azure; the web image exists so the full
stack runs with one command. `ANTHROPIC_API_KEY` in your shell or `.env`
enables live commentary.

## Updating the screenshots

`docs/*.png` are captured from a production build, so they never show the dev
overlay:

```bash
npm --prefix web run build
NEXT_PUBLIC_API_BASE=http://localhost:8001 npm --prefix web run start -- --port 3002 &
.venv/bin/python -m uvicorn api.main:app --port 8001 &
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless \
  --force-device-scale-factor=2 --hide-scrollbars --window-size=1440,1150 \
  --screenshot="$PWD/docs/outlook.png" http://localhost:3002/
```

Check the captured image before committing it. A screenshot taken against a
stale API server shows stale numbers, and it is not obvious from the file.
