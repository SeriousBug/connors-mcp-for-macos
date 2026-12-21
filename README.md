# Connor's MCP for MacOS (CMM Computer Use)

This is an app for MacOS that allows AI agents to control apps on your computer, including clicking, typing, scrolling, and taking screenshots. It integrates with almost all AI agents using the MCP protocol. It was built for safety and security first:

- AI agents need your approval in the app to connect
- When an agent uses an app, it requires you to approve which grants access temporarily
- Visible overlays show you what the agent is doing, with short delays so you can stop the agent if needed
- There is an emergency stop button and keyboard shortcut in case of rogue AI agents (Cmd+Esc)
- All text and screenshots your agent reads are scanned for SSNs, credit card numbers and API keys, and redacted
- You can pause or revoke access of agents at any time

## Screenshots

![Connection request tab showing opencode asking to connect to CMM.](.github/assets/connection.webp)
> All AI agents need your approval to connect.

![Screenshot showing the modal "Allow opencode to control LibrePCB" to ask for permission.](.github/assets/permission.webp)
> CMM always asks for permission before an agent can use an app.

![Same app as screenshot above, now with a cursor hovering over "Library Manager" with the text "Click Library Manager"](.github/assets/click.webp)
> You can watch the agents interact with apps, so you are always in control.

![Apps & Access tab of MCC, listing LibrePCB with a revoke button as well as a "Stop All Computer Control" button prominent in the corner.](.github/assets/apps-access.webp)
> Revoke access any time to any app, or hit the global emergency stop button.

## Install

<a href="https://github.com/SeriousBug/connors-mcp-for-macos/releases/download/latest/Connors-MCP.dmg">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/download-button-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset=".github/assets/download-button-light.svg">
    <img alt="Download Connor's MCP for macOS" src=".github/assets/download-button-light.svg">
  </picture>
</a>

Signed and notarized builds are shared here through Github. Updates will be
