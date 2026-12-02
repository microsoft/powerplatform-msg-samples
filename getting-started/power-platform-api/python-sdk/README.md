# Get started with the Python SDK

[![PyPI version](https://img.shields.io/pypi/v/powerplatform-management?label=PyPI&logo=pypi&logoColor=white)](https://pypi.org/project/powerplatform-management/)
[![Python](https://img.shields.io/badge/python-3.8%2B-3776AB?logo=python&logoColor=white)](https://www.python.org/downloads/)
[![PyPI downloads](https://img.shields.io/pypi/dm/powerplatform-management?label=downloads)](https://pypistats.org/packages/powerplatform-management)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](../../../LICENSE)

Use the [powerplatform-management](https://pypi.org/project/powerplatform-management/) package to call the
Power Platform API from Python.

| Step | What you'll do |
| --- | --- |
| [01-authenticate](01-authenticate/README.md) | Create a client and sign in, interactively or as a service principal |
| [02-first-call](02-first-call/README.md) | List the environments you can see |
| [03-paging-and-errors](03-paging-and-errors/README.md) | Page through results and handle API errors |
| [04-long-running-operations](04-long-running-operations/README.md) | Track an environment's lifecycle operations |

## Set up once

```powershell
cd getting-started/power-platform-api/python-sdk
python -m venv .venv
.venv\Scripts\activate          # macOS/Linux: source .venv/bin/activate
pip install -r requirements.txt

$env:PPAPI_CLIENT_ID = "<application (client) ID>"
$env:PPAPI_TENANT_ID = "<directory (tenant) ID>"
```

See [.env.example](.env.example) for every setting. Then run `python <step>/main.py`.

> [!NOTE]
> Samples in this repository are provided as-is, without warranty of any kind, and aren't supported Microsoft products.
> Review and test them before you use them in production.
