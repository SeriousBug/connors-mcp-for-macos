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

![Apps & Access tab of CMM, listing LibrePCB with a revoke button as well as a "Stop All Computer Control" button prominent in the corner.](.github/assets/apps-access.webp)
> Revoke access any time to any app, or hit the global emergency stop button.

![A screenshot showing an API key field on a web page, the API key is redacted with a black box](.github/assets/redaction.webp)

> Above is a screenshot an agent took using CMM. The black box was added automatically by CMM, you can see that the API key was detected and redacted.

## Install

<a href="https://github.com/SeriousBug/connors-mcp-for-macos/releases/latest/download/Connors-MCP.dmg">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/download-button-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset=".github/assets/download-button-light.svg">
    <img alt="Download Connor's MCP for macOS" src=".github/assets/download-button-light.svg">
  </picture>
</a>

Click the link above to download the latest release.
All releases are signed and notarized for security.
CMM has a built-in auto-update functionality and will keep itself updated.

### Requirements

- MacOS 15 or later
- Apple silicon (M chips or Neo) only

## FAQ

> ❓ Why does CMM require all these system permissions?

MacOS has a good security model, and won't let just any app read your screen or take control of your computer.
You first have to give these permissions to the app. This is why it is important to use a computer use MCP
that is built with safety first principles.

> ❓ I see an IP address and port, does that mean I'm exposing my computer to the internet?

No, CMM uses a device-local IP address, so only programs running on your computer can connect.
For further security, CMM requires apps to go through connection approval so unintended apps can't just connect to CMM and use your computer.

> ❓ Does CMM send any of my data to the internet?

CMM itself does not connect to the internet besides for updates, and does not collect or send information anywhere.
CMM does give the information to your AI agent, which may send the information to the internet.
To minimize the risk of exposure, CMM does **locally** review the information and redact anything that looks like credit card numbers, SSNs, or API keys.

## License

Connor's MCP for MacOS is open source and licensed under the [MIT license](https://github.com/SeriousBug/connors-mcp-for-macos/blob/main/LICENSE).
We make use of several open source libraries, for which we include license information in the app at the bottom of the settings page.
