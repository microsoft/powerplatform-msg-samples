# 01 · Authenticate with the C# SDK

Create a `ServiceClient` and prove that sign-in works.

## What you'll learn

- `ServiceClientFactory.Create` for interactive (delegated) sign-in
- `ServiceClientFactory.CreateConfidential` for a service principal with a client secret

## Run

```powershell
cd getting-started/power-platform-api/csharp-sdk/01-authenticate
dotnet run                          # interactive: a browser window opens
dotnet run -- --service-principal   # service principal: no browser
```

Expected output:

```text
Signed in. The Power Platform API returned 1 environment.
```

## How it works

The factory builds a client with an authentication provider for the
`https://api.powerplatform.com/.default` scope. The SDK signs in lazily on the first call, so the sample
requests one environment to confirm the token works.

A service principal needs an RBAC role, not application permissions. See
[assign an RBAC role](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment). Prefer a certificate or managed identity over client secrets in production.

**Next:** [02-first-call](../02-first-call/README.md)
