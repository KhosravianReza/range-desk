// Container Registry for the API image (tagged with the commit SHA by the deploy workflow).

@description('Registry name: globally unique, 5-50 alphanumeric characters.')
param name string

@description('Azure region.')
param location string = resourceGroup().location

@description('Tags applied to every resource.')
param tags object = {}

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' = {
  name: name
  location: location
  tags: tags
  sku: {
    name: 'Basic'
  }
  properties: {
    // No admin user (a shared username and password): pushes use the workflow's
    // OIDC identity, pulls use the API's managed identity.
    adminUserEnabled: false
  }
}

output name string = registry.name
output loginServer string = registry.properties.loginServer
