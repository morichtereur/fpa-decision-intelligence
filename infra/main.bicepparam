using 'main.bicep'

// Values for the one environment this project runs. The pipeline passes
// `image` on the command line with the commit's tag; this default only
// matters for a manual first deployment.
param appName = 'fpa-di'
param image = 'ghcr.io/morichtereur/fpa-decision-intelligence-api:latest'

param corsOrigins = 'https://fpa-decision-intelligence.vercel.app'

// Scale to zero: within the Container Apps free grant at demo traffic.
// Set to 1 before a live demo to avoid the cold start (ADR 0001).
param minReplicas = 0
param maxReplicas = 2

// Flip only after `az keyvault secret set` has stored anthropic-api-key,
// and only with a spend cap on that key.
param enableLiveCommentary = false
