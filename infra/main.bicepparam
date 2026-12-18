// Values for the staging session environment. Nothing secret lives in this file.
using 'main.bicep'

param environmentName = 'staging'
param postgresAdminLogin = 'rangedeskadmin'

// Set by the deploy workflow (a fresh random value per session). Deploying fails if it is missing.
param postgresAdminPassword = readEnvironmentVariable('POSTGRES_ADMIN_PASSWORD')
