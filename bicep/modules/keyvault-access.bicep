// ---------------------------------------------------------------------------
// Key Vault access for the TLS certificate, deployed into the vault's own
// subscription / resource group. Mirrors terraform/keyvault.tf.
//
// The certificate must exist before this runs (see bicep/README.md): Bicep
// cannot create Key Vault certificates, that is a data-plane operation.
// ---------------------------------------------------------------------------
param keyVaultName string
param secretName string

@allowed(['rbac', 'access_policy'])
param authorization string

@description('System-assigned identity object IDs of the collectors.')
param principalIds string[]

var roleKvSecretsUser = '4633458b-17de-408a-b874-0445c86b69e6' // Key Vault Secrets User

resource kv 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

// The certificate's backing secret (PEM: key + chain).
resource secret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' existing = {
  parent: kv
  name: secretName
}

// Preferred: RBAC scoped to the single secret, not the whole vault.
resource secretReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for p in principalIds: if (authorization == 'rbac') {
  name: guid(secret.id, p, roleKvSecretsUser)
  scope: secret
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleKvSecretsUser)
    principalId: p
    principalType: 'ServicePrincipal'
  }
}]

// Legacy vaults using access policies (vault-wide Get on secrets/certificates).
// 'add' merges with the vault's existing policies instead of replacing them.
resource accessPolicy 'Microsoft.KeyVault/vaults/accessPolicies@2023-07-01' = if (authorization == 'access_policy') {
  parent: kv
  name: 'add'
  properties: {
    accessPolicies: [for p in principalIds: {
      tenantId: subscription().tenantId
      objectId: p
      permissions: {
        secrets: ['get']
        certificates: ['get']
      }
    }]
  }
}
