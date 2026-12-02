# 01 · Create a connection

1. In [Power Automate](https://make.powerautomate.com), go to **Connections** > **New connection**.
2. Search for **Power Platform for Admins V2** and select it.
3. Sign in with the account the flow should run as.

The connection calls the Power Platform API on the signed-in account's behalf, so the flow can do only what that
account is allowed to do. For production flows, use a dedicated account with only the roles it needs, and use
connection references in solutions so you can move flows between environments.

See the [connector reference](https://learn.microsoft.com/connectors/powerplatformadminv2/) for supported authentication types and limits.

**Next:** [02-first-call](../02-first-call/README.md)
