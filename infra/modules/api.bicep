// API container app (serves the Angular shell too, ADR 0001), with its identity and pull permission.

@description('Container app name: lowercase, at most 32 characters.')
param name string

@description('Name of the API\'s user-assigned managed identity.')
param identityName string

@description('Azure region.')
param location string = resourceGroup().location

@description('Tags applied to every resource.')
param tags object = {}

@description('Resource ID of the Container Apps environment.')
param environmentId string

@description('Name of the Container Registry in this resource group.')
param registryName string

@description('Container image to run.')
param image string

@description('Suffix of the revision name. Empty: Azure generates one.')
param revisionSuffix string = ''

@description('Port the container listens on.')
param targetPort int

@description('PostgreSQL connection string, stored as a Container Apps secret.')
@secure()
param databaseConnectionString string

// Built-in role "AcrPull": read images, nothing else.
var acrPullRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '7f951dda-4ed3-4680-a7ca-43fe172d538d'
)

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: registryName
}

// User-assigned rather than system-assigned: it must exist and hold AcrPull
// before the app is created and pulls its first image.
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: identityName
  location: location
  tags: tags
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, identity.id, acrPullRoleId) // deterministic: redeploys don't duplicate it
  scope: registry
  properties: {
    roleDefinitionId: acrPullRoleId
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource app 'Microsoft.App/containerApps@2025-07-01' = {
  name: name
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single' // multiple revisions and traffic split come in B2
      ingress: {
        external: true
        targetPort: targetPort
        transport: 'auto'
        allowInsecure: false // HTTP is redirected to HTTPS
      }
      registries: [
        {
          server: registry.properties.loginServer
          identity: identity.id
        }
      ]
      secrets: [
        {
          name: 'db-connection-string'
          value: databaseConnectionString
        }
      ]
    }
    template: {
      // A changed secret alone doesn't create a revision; a new suffix does, so the app picks it up.
      revisionSuffix: revisionSuffix
      containers: [
        {
          name: 'api'
          image: image
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: [
            {
              name: 'ConnectionStrings__RangeDesk' // read as GetConnectionString("RangeDesk")
              secretRef: 'db-connection-string'
            }
          ]
        }
      ]
      scale: {
        minReplicas: 0 // scale to zero when idle: no cost between requests
        maxReplicas: 1
      }
    }
  }
  dependsOn: [
    acrPull
  ]
}

output fqdn string = app.properties.configuration.ingress.fqdn
