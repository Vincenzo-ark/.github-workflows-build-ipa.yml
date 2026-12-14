# VisionClaude server on Windows 11 with WSL2

This guide runs the channel server and Claude Code in Ubuntu under WSL2. The iOS app still connects to port `18790` on the Windows PC. The repository's `setup.sh` installs the iOS app toolchain and expects macOS; these steps install only the channel server and Claude Code.

## 1. Install WSL2 and Ubuntu

In an elevated PowerShell window:

```powershell
wsl --install -d Ubuntu
wsl --update
```

Restart Windows if prompted, then open Ubuntu and complete its first-run account setup.

## 2. Install Bun and Claude Code in Ubuntu

In the Ubuntu terminal:

```bash
sudo apt update
sudo apt install -y ca-certificates curl git unzip
curl -fsSL https://bun.sh/install | bash
source ~/.bashrc
bun --version
curl -fsSL https://claude.ai/install.sh | bash
claude --version
```

Run `claude` once and finish the normal sign-in flow. The install commands come from the vendors' official installers. Bun supports Linux and Windows; Claude Code supports Windows and WSL. WSL keeps this repository's Bash-based setup scripts usable. [Bun installation](https://bun.sh/docs/installation), [Claude Code setup](https://code.claude.com/docs/en/setup).

## 3. Clone the repository and install locked dependencies

```bash
git clone https://github.com/Vincenzo-ark/.github-workflows-build-ipa.yml.git visionclaude
cd visionclaude/ClaudeVision/channel
bun install --frozen-lockfile
```

Do not put the channel token, Anthropic credentials, or ElevenLabs keys in `.mcp.json` or a committed file. The server creates its token under `~/.claude/channels/visionclaude/.channel-token` with owner-only permissions.

## 4. Configure Claude Code's local MCP channel

From the repository root, create `.mcp.json` with an absolute Linux path to `server.ts`:

```json
{
  "mcpServers": {
    "visionclaude": {
      "command": "bun",
      "args": ["run", "/home/YOUR_LINUX_USER/visionclaude/ClaudeVision/channel/server.ts"]
    }
  }
}
```

Replace `YOUR_LINUX_USER` with the Ubuntu username. Start Claude Code from that repository root:

```bash
claude --dangerously-load-development-channels "server:visionclaude"
```

This enables the project's development channel. Claude Code still applies its normal tool permissions and approval prompts. Keep those prompts enabled for actions that modify files, send communications, or use other connected tools.

## 5. Start and check the server

The MCP configuration starts the server with Claude Code. In another Ubuntu terminal, check the HTTP listener and obtain the token locally:

```bash
curl -fsS http://127.0.0.1:18790/health
curl -fsS http://127.0.0.1:18790/token
```

The token endpoint accepts loopback connections only. The WebSocket and private file endpoints require `Authorization: Bearer <token>`; the token is not accepted in a URL. To test a sample frame from the PC, provide a local JPEG:

```bash
TOKEN="$(curl -fsS http://127.0.0.1:18790/token | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')"
curl -i -H "Authorization: Bearer $TOKEN" \
  -F "text=Describe this test image" \
  -F "source=iphone" \
  -F "image=@/absolute/path/to/test.jpg;type=image/jpeg" \
  http://127.0.0.1:18790/upload
```

A `204` response means the authenticated image upload reached the channel server. With Claude Code running, the message and image should arrive in its channel session.

## 6. Let the iPhone reach the Windows PC

Windows 11 22H2 and later supports WSL mirrored networking. Microsoft documents that mode as allowing LAN access to WSL services. Add this to `%USERPROFILE%\.wslconfig` if mirrored networking is not already enabled:

```ini
[wsl2]
networkingMode=mirrored
```

Apply the change from PowerShell:

```powershell
wsl --shutdown
```

Start Ubuntu and Claude Code again. The server binds to `0.0.0.0:18790`. If Windows Firewall blocks the port, create a rule limited to the Private profile:

```powershell
New-NetFirewallRule -DisplayName "VisionClaude WSL channel" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 18790 -Profile Private
```

Confirm the listener from PowerShell with `Test-NetConnection <PC_LAN_IP> -Port 18790`. On the iPhone, use `http://<PC_LAN_IP>:18790/health` in Safari as the network check. Use the private LAN address shown by `ipconfig`; do not open port 18790 on the router or forward it from the public internet.

For connections away from home, install Tailscale on Windows and iPhone and use the PC's Tailscale IP in VisionClaude. Keep port 18790 limited to trusted networks and your tailnet. WSL2 NAT and mirrored networking have different firewall and address behavior; Microsoft's WSL networking guide covers the supported modes and inbound firewall rules. [WSL networking](https://learn.microsoft.com/en-us/windows/wsl/networking), [WSL configuration](https://learn.microsoft.com/en-us/windows/wsl/wsl-config).

## 7. Configure VisionClaude and run the end-to-end check

In VisionClaude Settings, enter:

- **Host:** the Windows PC's private LAN IP, or its Tailscale IP when both devices are on the tailnet
- **Port:** `18790`
- **Channel Token:** the value returned by the local `/token` request

Tap **Connect** and confirm the app shows the channel as connected. For the end-to-end check, select the iPhone camera, capture or speak a prompt, confirm Claude receives the text and image, then confirm a reply plays through iPhone audio or the paired Bluetooth route. Switch to **Meta Ray-Ban** and repeat after Meta registration and camera permission are granted. A PC-side upload checks server ingestion; only the iPhone and glasses can verify DAT pairing, live frames, Bluetooth audio routing, and spoken replies.

The server's SMS action invokes `osascript`, which is macOS-specific. It is not available in this WSL2 setup; other MCP servers and tools configured in Claude Code remain independently available.
