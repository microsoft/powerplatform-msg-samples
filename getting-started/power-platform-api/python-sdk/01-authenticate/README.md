# 01 · Authenticate with the Python SDK

Create a client with an Azure Identity credential and prove that sign-in works.

## What you'll learn

- `InteractiveBrowserCredential` for interactive (delegated) sign-in
- `ClientSecretCredential` for a service principal
- Pointing the request adapter at the global endpoint, `https://api.powerplatform.com`

## Run

```powershell
python 01-authenticate/main.py                       # interactive: a browser window opens
python 01-authenticate/main.py --service-principal   # service principal: no browser
```

Expected output:

```text
Signed in. The Power Platform API returned 1 environment.
```

## How it works

Any [azure-identity](https://learn.microsoft.com/python/api/overview/azure/identity-readme) credential works.
The authentication provider requests the `https://api.powerplatform.com/.default` scope.
A service principal needs an [RBAC role](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment), not application permissions.

**Next:** [02-first-call](../02-first-call/README.md)
