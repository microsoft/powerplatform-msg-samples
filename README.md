# Power Platform Manage, Secure, and Govern samples

Ready-to-run samples that show administrators and developers how to **manage**, **secure**, and **govern**
Microsoft Power Platform at scale with the [Power Platform API](https://learn.microsoft.com/rest/api/power-platform/) and the tools built on it.

Every sample in this repository calls the public Power Platform API on its global endpoint,
`https://api.powerplatform.com`, using documented operations and API versions.

> [!NOTE]
> Samples in this repository are provided as-is, without warranty of any kind, and aren't supported Microsoft products.
> Review and test them before you use them in production.

## Start here

New to the Power Platform API? Pick the tool you know best and work through the four steps in
[getting-started](getting-started/power-platform-api/README.md). Each step builds on the one before it.

| Tool | Best for | Start |
| --- | --- | --- |
| **C# SDK** [![NuGet](https://img.shields.io/nuget/v/Microsoft.PowerPlatform.Management?label=NuGet&logo=nuget)](https://www.nuget.org/packages/Microsoft.PowerPlatform.Management) | .NET apps, services, and Azure Functions | [csharp-sdk](getting-started/power-platform-api/csharp-sdk/README.md) |
| **Python SDK** [![PyPI](https://img.shields.io/pypi/v/powerplatform-management?label=PyPI&logo=pypi&logoColor=white)](https://pypi.org/project/powerplatform-management/) | Scripts, notebooks, and data work | [python-sdk](getting-started/power-platform-api/python-sdk/README.md) |
| **PAC CLI** | Command-line admins and CI/CD pipelines | [pac-cli](getting-started/power-platform-api/pac-cli/README.md) |
| **Power Platform for Admins V2 connector** | Low-code automation in Power Automate and Logic Apps | [adminv2-connector](getting-started/power-platform-api/adminv2-connector/README.md) |

## Samples by area

Once you can authenticate and make a call, browse samples by the job you need to do.

| Area | What you'll find |
| --- | --- |
| [Governance](samples/governance/README.md) | Connector policies, inventory, tenant settings, and compliance reporting |
| [Security](samples/security/README.md) | Role-based access control, role assignments, identity, and network controls |
| [Management](samples/management/README.md) | Environments, lifecycle operations, ALM, and capacity |

## Repository layout

```text
getting-started/
  power-platform-api/
    csharp-sdk/ · python-sdk/ · pac-cli/ · adminv2-connector/
      01-authenticate/ · 02-first-call/ · 03-paging-and-errors/ · 04-long-running-operations/
samples/
  governance/ · security/ · management/
    <tech>/<sample-name>/
```

## Contributing

We welcome contributions. Read [CONTRIBUTING.md](CONTRIBUTING.md) and the
[sample guidelines](SAMPLE_GUIDELINES.md) before you open a pull request.

## Trademarks

This project may contain trademarks or logos for projects, products, or services. Authorized use of Microsoft
trademarks or logos is subject to and must follow
[Microsoft's Trademark & Brand Guidelines](https://www.microsoft.com/legal/intellectualproperty/trademarks/usage/general).
Use of Microsoft trademarks or logos in modified versions of this project must not cause confusion or imply Microsoft sponsorship.
Any use of third-party trademarks or logos is subject to those third parties' policies.
