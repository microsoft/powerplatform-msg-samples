# Sample guidelines

These house rules are for the maintainers who write samples on the Power Platform product team. They keep every
sample consistent, safe to publish, and easy to follow. Reviewers use them, and the pull request checklist and CI
enforce most of them.

## House rules

1. **Use only the global Power Platform API endpoint.** When a sample calls the Power Platform API, every call goes
   to `https://api.powerplatform.com`. Never call tenant-specific or environment-specific hosts. They aren't public or
   supported. Address an environment by putting its ID in the request path, for example
   `https://api.powerplatform.com/environmentmanagement/environments/{environmentId}`.
   The `host-check` workflow fails any pull request that adds another Power Platform API host.
2. **Use public, documented capabilities only.** For the Power Platform API, pin an `api-version` (for example
   `2024-10-01`) and link to the operation's page in the
   [Power Platform API reference](https://learn.microsoft.com/rest/api/power-platform/). For other tools, link to
   their official documentation.
3. **Never commit secrets or real identifiers.** No client secrets, tokens, certificates, tenant IDs, environment
   IDs, user names, or internal or test endpoints. Read configuration from environment variables or user secrets,
   and ship placeholders (for example `.env.example`).
4. **One scenario per sample.** If a sample needs a second "and", split it. Samples are self-contained: no shared
   code folders, so readers can copy one folder and run it.
5. **Assume getting-started step 01.** Link to the authentication step for your tech instead of repeating it.
6. **Least privilege.** List the exact [permissions](https://learn.microsoft.com/power-platform/admin/programmability-authentication-v2) or RBAC role the sample needs, and use the
   smallest one that works.
7. **Name things predictably.** Kebab-case folders, verb-first sample names (`list-environments`), and one
   `README.md` in every folder.
8. **Keep dependencies minimal and current.** Prefer the official SDKs. Dependabot keeps them updated.
9. **No telemetry.** Samples don't collect or send usage data.

## README template

Copy this into `README.md` for every new sample.

````markdown
# <Sample title: what it does, in a few words>

<One sentence: the admin outcome this sample delivers.>

![Diagram or screenshot](media/overview.png)

| | |
| --- | --- |
| **Area** | Governance / Security / Management |
| **Tech** | C# SDK / Python SDK / Power Platform CLI / AdminV2 connector / ... |
| **APIs used** | [Operation name](link to the API reference) |
| **Required permissions** | `Namespace.Resource.Action`, or RBAC role `<role>` |
| **Level** | Beginner / Intermediate / Advanced |

## What you'll learn

- <Concept 1>
- <Concept 2>

## Prerequisites

- Complete [getting-started step 01](../../../../getting-started/power-platform-api/README.md) for your tech.
- <Anything else: licenses, roles, tools and versions>

## Configure

<Environment variables or settings to set. Never put secrets in files.>

## Run

<Exact commands or steps, with expected output.>

## How it works

<Walk through the important parts of the code or flow.>

## Clean up

<How to undo anything the sample created or changed.>

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| <Error> | <What to do> |

> [!NOTE]
> This sample is provided as-is, without warranty of any kind, and isn't a supported Microsoft product.
````
