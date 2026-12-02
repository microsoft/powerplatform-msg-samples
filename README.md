# Power Platform Manage, Secure, and Govern samples

Ready-to-run samples from the Microsoft Power Platform product team that show administrators and developers how to
**manage**, **secure**, and **govern** Power Platform at scale, using tools like the
[Power Platform API](https://learn.microsoft.com/rest/api/power-platform/), its SDKs, the Power Platform CLI,
and Power Automate.

Every sample uses public, documented capabilities. Samples that call the Power Platform API use only its global
endpoint, `https://api.powerplatform.com`.

> [!NOTE]
> Samples in this repository are provided as-is, without warranty of any kind, and aren't supported Microsoft products.
> Review and test them before you use them in production.

## Start here

New to the Power Platform API? Pick the tool you know best and work through the four steps in
[getting-started](getting-started/power-platform-api/README.md). Each step builds on the one before it, and the
samples assume you've finished step 01.

| Tool | Best for | Start |
| --- | --- | --- |
| **C# SDK** [![NuGet](https://img.shields.io/nuget/v/Microsoft.PowerPlatform.Management?label=NuGet&logo=nuget)](https://www.nuget.org/packages/Microsoft.PowerPlatform.Management) | .NET apps, services, and Azure Functions | [csharp-sdk](getting-started/power-platform-api/csharp-sdk/README.md) |
| **Python SDK** [![PyPI](https://img.shields.io/pypi/v/powerplatform-management?label=PyPI&logo=pypi&logoColor=white)](https://pypi.org/project/powerplatform-management/) | Scripts, notebooks, and data work | [python-sdk](getting-started/power-platform-api/python-sdk/README.md) |
| **Power Platform CLI** | Command-line admins and CI/CD pipelines | [pac-cli](getting-started/power-platform-api/pac-cli/README.md) |
| **Power Platform for Admins V2 connector** | Low-code automation in Power Automate and Logic Apps | [adminv2-connector](getting-started/power-platform-api/adminv2-connector/README.md) |

## Samples by area

Browse samples by the job you need to do. Within each area, samples are grouped by tech.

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

## Feedback and sample requests

The Power Platform product team maintains these samples, and we don't accept pull requests from the community.
We'd love your feedback, though:

- **Something doesn't work?** [Report a sample bug](https://github.com/microsoft/powerplatform-msg-samples/issues/new?template=sample-bug.yml).
- **Want a sample we don't have?** [Request a sample](https://github.com/microsoft/powerplatform-msg-samples/issues/new?template=sample-request.yml).

See [CONTRIBUTING.md](CONTRIBUTING.md) for details. To report a security vulnerability, follow [SECURITY.md](SECURITY.md).

## Trademarks

This project may contain trademarks or logos for projects, products, or services. Authorized use of Microsoft
trademarks or logos is subject to and must follow
[Microsoft's Trademark & Brand Guidelines](https://www.microsoft.com/legal/intellectualproperty/trademarks/usage/general).
Use of Microsoft trademarks or logos in modified versions of this project must not cause confusion or imply Microsoft sponsorship.
Any use of third-party trademarks or logos is subject to those third parties' policies.
