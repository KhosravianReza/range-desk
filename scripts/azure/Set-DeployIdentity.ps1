<#
.SYNOPSIS
One-time setup: lets the deploy workflow sign in to Azure through GitHub OIDC, without a stored secret.

.DESCRIPTION
Creates or updates, matched by name:
- GitHub environment `staging`: deployments from main only.
- Entra app registration and service principal. They live in the tenant, not in a resource group,
  so they survive every teardown and cost nothing.
- Federated credential: Azure trusts only tokens from this repo's `staging` environment.
- Role assignments on the subscription (the workflow creates the resource group):
  Contributor, and Role Based Access Control Administrator limited to giving AcrPull to service principals.
- Environment variables AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID: identifiers, not secrets.
Uses the current `az login` and `gh auth login`. Dry run by default; -Apply makes the changes.

.EXAMPLE
.\scripts\azure\Set-DeployIdentity.ps1
.\scripts\azure\Set-DeployIdentity.ps1 -Apply
#>
param(
    [switch] $Apply
)
. (Join-Path $PSScriptRoot '..\github\Common.ps1')

$environment = 'staging'
$appName = "rangedesk-github-$environment"
$credentialName = "github-$environment"

function Invoke-Az {
    # Runs az; returns stdout as one string; throws if az fails (az prints its own error).
    $out = & az @args
    if ($LASTEXITCODE -ne 0) { throw "az $($args[0..2] -join ' ') failed (exit $LASTEXITCODE)." }
    return ($out -join "`n")
}

function Invoke-WithJsonFile($Body, [scriptblock] $Action) {
    # Passes JSON through a file: Windows PowerShell strips the quotes from inline JSON arguments.
    $file = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($file, ($Body | ConvertTo-Json -Depth 5))   # UTF-8 without a BOM
        & $Action $file
    }
    finally { Remove-Item $file }
}

function Write-Step([bool] $Exists, [string] $Text) {
    $verb = if ($Exists) { 'exists:' } else { 'create:' }
    Write-Host "$verb $Text" -ForegroundColor Cyan
}

# Read the current state.
$repo = Get-Repo
$account = Invoke-Az account show -o json | ConvertFrom-Json
$scope = "/subscriptions/$($account.id)"

# GitHub states the subject prefix itself: newer repos use immutable IDs (repo:owner@id/name@id).
$oidc = Invoke-Gh api "repos/$repo/actions/oidc/customization/sub" | ConvertFrom-Json
$prefix = if ($oidc.sub_claim_prefix) { $oidc.sub_claim_prefix } else { "repo:$repo" }
$subject = "${prefix}:environment:$environment"

$environments = @((Invoke-Gh api "repos/$repo/environments" --jq '.environments[].name') -split "`n")
$appId = Invoke-Az ad app list --filter "displayName eq '$appName'" --query '[0].appId' -o tsv
$principalId = ''
$credential = $null
$roles = @()
if ($appId) {
    $principalId = Invoke-Az ad sp list --filter "appId eq '$appId'" --query '[0].id' -o tsv
    $credential = Invoke-Az ad app federated-credential list --id $appId -o json | ConvertFrom-Json |
        ForEach-Object { $_ } | Where-Object { $_.name -eq $credentialName }
}
if ($principalId) {
    $roles = @((Invoke-Az role assignment list --assignee $principalId --scope $scope --query '[].roleDefinitionName' -o tsv) -split "`n")
}

# The Bicep assigns AcrPull to the API's identity, which Contributor may not do. The condition keeps
# this identity from giving anyone, itself included, any other role.
$acrPull = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
$limit = { param($source) "@$source[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$acrPull} AND @$source[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}" }
$condition = "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR ($(& $limit 'Request')))" +
    " AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR ($(& $limit 'Resource')))"
$contributor = 'Contributor'
$rbacAdmin = 'Role Based Access Control Administrator'

# Show the plan.
Write-Host "Repo $repo, subscription '$($account.name)'"
Write-Step ($environments -contains $environment) "GitHub environment '$environment'  [main only]"
Write-Step ([bool]$appId) "app registration '$appName'"
Write-Step ([bool]$principalId) 'service principal'
Write-Step ([bool]$credential) "federated credential '$credentialName'  [$subject]"
Write-Step ($roles -contains $contributor) "role '$contributor' on the subscription"
Write-Step ($roles -contains $rbacAdmin) "role '$rbacAdmin' on the subscription  [AcrPull to service principals only]"
Write-Host "set:    AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID in environment '$environment'" -ForegroundColor Cyan

if (-not $Apply) { Write-Host 'Dry run: nothing was changed. Add -Apply to make the changes.'; return }

# GitHub environment first: Azure must not trust it before it is limited to main.
Invoke-WithJsonFile @{ deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } } {
    param($file) $null = Invoke-Gh api --method PUT "repos/$repo/environments/$environment" --input $file
}
$branches = @((Invoke-Gh api "repos/$repo/environments/$environment/deployment-branch-policies" --jq '.branch_policies[].name') -split "`n")
if ($branches -notcontains 'main') {
    $null = Invoke-Gh api --method POST "repos/$repo/environments/$environment/deployment-branch-policies" -f name=main
}

if (-not $appId) { $appId = Invoke-Az ad app create --display-name $appName --sign-in-audience AzureADMyOrg --query appId -o tsv }
if (-not $principalId) { $principalId = Invoke-Az ad sp create --id $appId --query id -o tsv }

Invoke-WithJsonFile @{
    name = $credentialName; issuer = 'https://token.actions.githubusercontent.com'
    subject = $subject; audiences = @('api://AzureADTokenExchange')
} {
    param($file)
    if ($credential) { $null = Invoke-Az ad app federated-credential update --id $appId --federated-credential-id $credential.id --parameters "@$file" }
    else { $null = Invoke-Az ad app federated-credential create --id $appId --parameters "@$file" }
}

# Object ID and type given explicitly, so a just-created principal needn't be looked up in Entra ID.
$assignee = '--assignee-object-id', $principalId, '--assignee-principal-type', 'ServicePrincipal', '--scope', $scope
if ($roles -notcontains $contributor) { $null = Invoke-Az role assignment create --role $contributor @assignee }
if ($roles -notcontains $rbacAdmin) {
    $null = Invoke-Az role assignment create --role $rbacAdmin @assignee --condition $condition --condition-version 2.0
}

$variables = [ordered]@{ AZURE_CLIENT_ID = $appId; AZURE_TENANT_ID = $account.tenantId; AZURE_SUBSCRIPTION_ID = $account.id }
foreach ($name in $variables.Keys) {
    $null = Invoke-Gh variable set $name --repo $repo --env $environment --body $variables[$name]
}
Write-Host "Done: the workflow can sign in as '$appName'." -ForegroundColor Green
