# 01 · Authenticate with the Power Platform CLI

The Power Platform CLI stores sign-ins as **auth profiles** and uses the active one for every command.

## Interactive sign-in

```powershell
pac auth create --name admin
```

A browser window opens. On a machine without a browser, add `--deviceCode`.

## Service principal

```powershell
pac auth create --name automation `
  --applicationId $env:PPAPI_CLIENT_ID `
  --clientSecret $env:PPAPI_CLIENT_SECRET `
  --tenant $env:PPAPI_TENANT_ID
```

Keep the secret in an environment variable or your pipeline's secret store, never in a script. In pipelines,
prefer federated credentials (`--githubFederated` or `--azureDevOpsFederated`) or `--managedIdentity`.
A service principal needs an [RBAC role](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment).

## Check which profile is active

```powershell
pac auth list
pac auth select --name admin
pac auth who
```

> [!WARNING]
> `pac auth token` prints a live access token. Use it only for local debugging, and never paste the output
> into issues, chats, or logs.

**Next:** [02-first-call](../02-first-call/README.md)
