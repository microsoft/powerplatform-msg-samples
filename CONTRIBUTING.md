# Contributing

The Microsoft Power Platform product team maintains these samples. **We don't accept pull requests from the
community**, but we welcome issues: they tell us what's broken and which samples to build next.

## Open an issue

| You want to | Use |
| --- | --- |
| Report a sample that doesn't work as documented | [Sample bug](https://github.com/microsoft/powerplatform-msg-samples/issues/new?template=sample-bug.yml) |
| Ask for a sample we don't have yet | [Sample request](https://github.com/microsoft/powerplatform-msg-samples/issues/new?template=sample-request.yml) |

Before you open an issue, search the existing ones, and remove tokens, tenant IDs, environment IDs, and other
identifiers from anything you paste.

**Don't report security vulnerabilities in issues.** Follow [SECURITY.md](SECURITY.md) instead.

Pull requests from outside the maintainer team are closed without review. If you have an idea or a fix, open an
issue and describe it there.

This project has adopted the [Microsoft Open Source Code of Conduct](https://opensource.microsoft.com/codeofconduct/).
For more information see the [Code of Conduct FAQ](https://opensource.microsoft.com/codeofconduct/faq/) or
contact [opencode@microsoft.com](mailto:opencode@microsoft.com) with any additional questions or comments.

## For maintainers

Maintainers on the Power Platform product team add samples like this:

1. **Track it.** Link a sample request issue, or open one, so the work is visible.
2. **Pick the location.** Samples live in `samples/<area>/<tech>/<sample-name>/`, where
   - `<area>` is `governance`, `security`, or `management`
   - `<tech>` is one of `csharp-sdk`, `python-sdk`, `pac-cli`, `adminv2-connector`, `powershell`, `typescript`, `code-apps`, `managed-apps`, `power-automate`, or `copilot-studio`
   - `<sample-name>` is a kebab-case, verb-first name, such as `list-environments` or `block-connector-tenant-wide`
3. **Follow the house rules** in [SAMPLE_GUIDELINES.md](SAMPLE_GUIDELINES.md), and write the README from its template.
4. **Open a pull request** and complete the checklist. CI checks hosts, secrets, links, Markdown, and builds, and
   [CODEOWNERS](.github/CODEOWNERS) requests a review from the area owner.
5. **Publish a download (optional).** For samples that customers download and run, such as scripts, list a
   `| **Version** | <version> |` row in the README's table. After the pull request merges, push a tag named
   `<sample-folder>-v<version>` (for example, `dataverse-migration-toolkit-v1.4`). The `release-sample` workflow zips the
   sample folder and publishes it as a GitHub release.
