# Security policy

## Reporting a vulnerability

Please report security issues privately through GitHub's
[private vulnerability reporting](https://github.com/fantomsuj/notion-pip/security/advisories/new)
rather than in a public issue.

Include the Perch version, your macOS version, steps to reproduce, and what an
attacker could do. Don't include Notion passwords, session cookies, or private
page content.

I aim to acknowledge reports within a few days and to ship a fix, or explain
the decision, before details are made public.

## Scope

Of particular interest:

- The local agent listener (`Allow local agents`), its discovery file and token.
- The embedded Notion session: navigation policy, script bridges, sign-in
  handoff, and the sign-in popup.
- The `perch://` URL scheme.
- Updates delivered through Sparkle.

Bugs in Notion itself should go to Notion.

## Supported versions

Only the latest released version receives security fixes.
