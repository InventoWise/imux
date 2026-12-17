# Security Policy

## Reporting a vulnerability

Please **do not open a public issue** for security problems.

Report privately through GitHub: go to the **Security** tab of this repository and choose **Report a vulnerability** (GitHub private vulnerability reporting). We aim to acknowledge reports within 7 days.

Relevant areas include, for example:

- the in-app updater (Sparkle feed, signature verification),
- the `imux://` URL scheme and the Finder extension,
- shell integration hooks written into your shell startup files,
- anything that could run commands in a pane without the user asking.

## Supported versions

Only the latest released version receives fixes. iMux updates itself; please update before reporting.
