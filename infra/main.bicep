// Azure hosting for the API half of the accelerator.
//
// One resource group, six resources:
//
//   Log Analytics ──┬── Container Apps environment ── Container App (API)
//                   └── Application Insights              │
//   Managed identity ── Key Vault (role: Secrets User) ───┘
//
// The image comes from GitHub Container Registry, built and pushed by
// .github/workflows/deploy.yml. The frontend stays on Vercel and reaches the
// app's FQDN through NEXT_PUBLIC_API_BASE. Design decisions are recorded in
// docs/adr/.
//
// Deploy: see DEPLOY.md, "Azure". Parameters live in main.bicepparam; the
// pipeline overrides `image` with the commit's tag.

targetScope = 'resourceGroup'

@description('Short name used to derive every resource name.')
@minLength(3)
@maxLength(20)
param appName string = 'fpa-di'

@description('Azure region. Defaults to the resource group\'s.')
param location string = resourceGroup().location

@description('Full image reference, e.g. ghcr.io/owner/repo-api:<sha>.')
param image string

@description('Browser origins allowed to call the API (comma-separated).')
param corsOrigins string = 'https://fpa-decision-intelligence.vercel.app'

@description('Regex for additional origins, e.g. Vercel preview deployments.')
param corsOriginRegex string = '^https://fpa-decision-intelligence-.*\\.vercel\\.app$'

@description('Minimum replicas. 0 = scale to zero: no compute charge while idle, a cold start of a few seconds on the first request (ADR 0001).')
@minValue(0)
@maxValue(3)
param minReplicas int = 0

@description('Maximum replicas under load.')
@minValue(1)
@maxValue(10)
param maxReplicas int = 2

@description('Serve /api/commentary/live. Requires a secret named anthropic-api-key in the Key Vault first (DEPLOY.md). Off by default: the endpoint is public and billable.')
param enableLiveCommentary bool = false

@description('Log retention in days.')
@minValue(30)
@maxValue(730)
param logRetentionDays int = 30

param tags object = {
  app: 'fpa-decision-intelligence'
  managedBy: 'bicep'
}

// Key Vault names are global and capped at 24 characters.
var suffix = take(uniqueString(resourceGroup().id), 6)
var keyVaultName = take('kv-${appName}-${suffix}', 24)
var anthropicSecretName = 'anthropic-api-key'

// Built-in role: read secret values, nothing else.
var keyVaultSecretsUserRoleId = '4633458b-17de-408a-b874-0445c86b69e6'

// --- Observability ------------------------------------------------------------

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${appName}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: logRetentionDays
  }
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${appName}'
  location: location
  tags: tags
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
    IngestionMode: 'LogAnalytics'
  }
}

// --- Identity and secrets -----------------------------------------------------

// User-assigned rather than system-assigned: it exists before the app does,
// so its Key Vault role can be granted before the app's first revision tries
// to read a secret. With a system identity the first revision races the role
// assignment and fails.
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${appName}'
  location: location
  tags: tags
}

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: keyVaultName
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: { family: 'A', name: 'standard' }
    // Azure RBAC instead of access policies: one permission model for the
    // whole resource group, and grants show up in the same audit trail.
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    publicNetworkAccess: 'Enabled'
  }
}

resource secretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vault.id, identity.id, keyVaultSecretsUserRoleId)
  scope: vault
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', keyVaultSecretsUserRoleId)
  }
}

// --- Compute ------------------------------------------------------------------

resource env 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${appName}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
  }
}

// The secret value never passes through this template or the pipeline: the
// app holds a reference to the vault, resolved by the managed identity.
var liveCommentarySecrets = enableLiveCommentary
  ? [
      {
        name: anthropicSecretName
        keyVaultUrl: '${vault.properties.vaultUri}secrets/${anthropicSecretName}'
        identity: identity.id
      }
    ]
  : []

var liveCommentaryEnv = enableLiveCommentary
  ? [
      { name: 'ANTHROPIC_API_KEY', secretRef: anthropicSecretName }
    ]
  : []

resource api 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-${appName}-api'
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity.id}': {} }
  }
  properties: {
    managedEnvironmentId: env.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8000
        transport: 'auto'
        allowInsecure: false
      }
      secrets: concat(
        [
          {
            name: 'appinsights-connection-string'
            value: appInsights.properties.ConnectionString
          }
        ],
        liveCommentarySecrets
      )
    }
    template: {
      containers: [
        {
          name: 'api'
          image: image
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: concat(
            [
              { name: 'CORS_ORIGINS', value: corsOrigins }
              { name: 'CORS_ORIGIN_REGEX', value: corsOriginRegex }
              { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', secretRef: 'appinsights-connection-string' }
              { name: 'OTEL_SERVICE_NAME', value: 'fpa-decision-intelligence-api' }
              { name: 'LOG_LEVEL', value: 'INFO' }
            ],
            liveCommentaryEnv
          )
          probes: [
            {
              // Forecasts and the Monte Carlo are computed on first use; give
              // a cold replica time before liveness can restart it.
              type: 'Startup'
              httpGet: { path: '/api/health', port: 8000 }
              initialDelaySeconds: 2
              periodSeconds: 3
              failureThreshold: 20
            }
            {
              type: 'Liveness'
              httpGet: { path: '/api/health', port: 8000 }
              periodSeconds: 30
              failureThreshold: 3
            }
            {
              type: 'Readiness'
              httpGet: { path: '/api/health', port: 8000 }
              periodSeconds: 10
              failureThreshold: 3
            }
          ]
        }
      ]
      scale: {
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        rules: [
          {
            name: 'http'
            http: { metadata: { concurrentRequests: '20' } }
          }
        ]
      }
    }
  }
  // A revision that references the vault must not start before its identity
  // may read it.
  dependsOn: [secretsUser]
}

output apiUrl string = 'https://${api.properties.configuration.ingress.fqdn}'
output keyVaultName string = vault.name
output appInsightsName string = appInsights.name
output logAnalyticsWorkspace string = logs.name
