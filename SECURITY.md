# Security Policy

## Supported Versions

SC7Labs Rack is currently in active pre-release development.

Security maintenance focuses on the latest official release candidate and the current maintained `main` branch.

| Version | Security support |
| --- | --- |
| Latest official release candidate | Supported |
| Current `main` branch | Supported |
| Previous release candidates | Best effort |
| Unofficial builds and modified forks | Not supported |

Users are encouraged to keep their installations up to date.

## Reporting a Vulnerability

Please report suspected security vulnerabilities privately through [GitHub Private Vulnerability Reporting](https://github.com/SC7Labs/sc7-rack/security/advisories/new).

Do not disclose unresolved vulnerabilities through public GitHub issues, discussions or pull requests.

When reporting a vulnerability, please include:

- The affected SC7Labs Rack version or commit.
- Operating system and desktop environment.
- A description of the vulnerability and its potential impact.
- Steps to reproduce the issue.
- Relevant logs or supporting evidence, with sensitive information removed.

## Security Scope

Security reports are particularly welcome concerning:

- Installation and update mechanisms.
- Clipboard handling and cross-compositor communication.
- Wayland protocol interactions.
- Privilege escalation and permission boundaries.
- Bundled and patched native components.
- Dependency and software supply-chain security.
- Unauthorized access to local files or sensitive information.

## Vulnerability Management

SC7Labs aims to investigate reported vulnerabilities, assess their impact, qualify compatible corrections and verify remediation before distributing fixes.

Vulnerabilities originating from upstream dependencies may require coordination with their respective maintainers.

As an independently maintained project, response and remediation times depend on severity, complexity and available resources.

## Responsible Disclosure

Please allow reasonable time for investigation and remediation before publicly disclosing a vulnerability.

SC7Labs appreciates good-faith security research conducted without compromising other users, their systems or their data.

Thank you for helping improve the security of SC7Labs Rack.
