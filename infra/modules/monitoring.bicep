// Log Analytics workspace: the Container Apps environment sends its logs here.

@description('Workspace name.')
param name string

@description('Azure region.')
param location string = resourceGroup().location

@description('Tags applied to every resource.')
param tags object = {}

resource workspace 'Microsoft.OperationalInsights/workspaces@2025-02-01' = {
  name: name
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    workspaceCapping: {
      // Hard daily ingestion cap: about 4.5 GB a month at most, inside the free 5 GB.
      dailyQuotaGb: json('0.15')
    }
  }
}

// No shared key here: outputs are stored in plain text in the deployment history.
output name string = workspace.name
