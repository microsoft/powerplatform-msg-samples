# Contributing

Thanks for helping other Power Platform admins and developers. This guide explains how to propose and submit a sample.

## Contributor License Agreement

This project welcomes contributions and suggestions. Most contributions require you to agree to a
Contributor License Agreement (CLA) declaring that you have the right to, and actually do, grant us
the rights to use your contribution. For details, visit <https://cla.opensource.microsoft.com>.

When you submit a pull request, a CLA bot will automatically determine whether you need to provide
a CLA and decorate the PR appropriately (for example, status check or comment). Simply follow the instructions
provided by the bot. You will only need to do this once across all repos using our CLA.

This project has adopted the [Microsoft Open Source Code of Conduct](https://opensource.microsoft.com/codeofconduct/).
For more information see the [Code of Conduct FAQ](https://opensource.microsoft.com/codeofconduct/faq/) or
contact [opencode@microsoft.com](mailto:opencode@microsoft.com) with any additional questions or comments.

## How to add a sample

1. **Propose it.** Open a [new sample proposal](https://github.com/microsoft/powerplatform-msg-samples/issues/new?template=new-sample-proposal.yml) so we can agree on scope and placement.
2. **Pick the location.** Samples live in `samples/<area>/<tech>/<sample-name>/`, where
   - `<area>` is `governance`, `security`, or `management`
   - `<tech>` is one of `csharp-sdk`, `python-sdk`, `pac-cli`, `adminv2-connector`, `powershell`, `typescript`, `code-apps`, `managed-apps`, `power-automate`, or `copilot-studio`
   - `<sample-name>` is a kebab-case, verb-first name, such as `list-environments` or `block-connector-tenant-wide`
3. **Follow the house rules.** Read [SAMPLE_GUIDELINES.md](SAMPLE_GUIDELINES.md). The most important rule: call only `https://api.powerplatform.com`.
4. **Write the README** from the template in the guidelines.
5. **Open a pull request** and complete the checklist. CI checks hosts, secrets, links, Markdown, and builds.

## Reporting problems

Found a bug in a sample? Open a [sample bug](https://github.com/microsoft/powerplatform-msg-samples/issues/new?template=sample-bug.yml).
For security issues, follow [SECURITY.md](SECURITY.md) instead.
