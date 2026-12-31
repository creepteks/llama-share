# llama-share

Runs llama.cpp on one Windows machine and shares its models with the computers on your network. You manage it from a web page, so the GUI works on Windows, Mac and Linux without installing anything there.

All models are offered at the same time on **one port**. llama-server's router starts a separate server process for each model and picks the right one from the model name in each request. A second port is not needed.

## 1. Install on the server

Needs 64-bit Windows with PowerShell 5.1, which Windows 10 and 11 include. Copy the whole `llama-share` folder to that machine and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-LlamaShare.ps1
```

It asks:

1. **Whether to install as a Windows service,** and if so, in which folder. No is the default; see [Run as a Windows service](#run-as-a-windows-service).
1. **Which llama.cpp to use.** It looks on `PATH`, in `C:\llama.cpp`, and in winget and scoop folders. You can use one it finds (its programs are copied, the original is not touched) or download the latest official build, chosen for your GPU.
1. **Where your models are, or should be downloaded to.** The folder is saved system-wide in the `LLAMA_CACHE` environment variable, so other llama.cpp tools use it too. It offers to add the `.gguf` files already there.
1. **Whether to run securely.** Yes (the default) means the GUI needs an admin token and the API needs an API key. No means neither needs anything; see [Security](#security) first.
1. **Whether to reuse the admin token and API key,** if they exist from an earlier run. Reuse is the default. They are created once and kept in `.env` in the install folder.

It then starts the server and prints a GUI link and, when secure, an API key. The manager keeps running in the background without a window, so you can close the installer's window and there is nothing else to start. Windows asks for administrator rights to set the variable for all users and to open the firewall.

| Option | Meaning |
|---|---|
| `-Backend cuda13` | Force a build: `cuda13`, `cuda12`, `vulkan`, `rocm`, `sycl`, `cpu` |
| `-ModelsDir D:\models` | Models folder; skips the question |
| `-LlamaDir C:\llama.cpp` | Use this existing llama.cpp; skips the question |
| `-Download` | Download even if llama.cpp is already installed |
| `-Security Off` | Run without admin token and API key; `On` requires them. Skips the question |
| `-Keys Reuse` | Keep the existing admin token and API key; `Regenerate` replaces them. Skips the question |
| `-NoEnvironment` | Do not set `LLAMA_CACHE` |
| `-InstallDir D:\LlamaShare` | Install folder, which also holds `.env`. Default is `%LOCALAPPDATA%\LlamaShare` |
| `-Port 8080 -GuiPort 8081` | Model port and GUI port |
| `-AutoStart Boot` | Start with Windows instead of at sign-in (needs administrator rights once) |
| `-AutoStart Service` | Install as a Windows service. Any `-AutoStart` value skips the question about the service |
| `-NoFirewall` | Leave the firewall alone |
| `-Uninstall` | Remove it; add `-RemoveData` to also delete settings, keys and downloaded models |

Run the installer again to update llama.cpp. Models and settings are kept, and so are the keys unless you ask for new ones. If you used your own `-InstallDir`, give it again (the folder of a service is found by itself). A normal terminal is enough: a running copy is stopped first, and Windows only asks for administrator rights if that copy runs as administrator and does not stop by itself.

It changes: the install folder, the models folder, the `LLAMA_CACHE` variable, one Startup shortcut (or one scheduled task or service) and one firewall rule. Uninstalling leaves `LLAMA_CACHE` in place. Models you added from the models folder can be deleted from disk in the GUI. Turn off sleep on the server, or it will drop off the network.

A Mac or Linux machine cannot be the *server* with this installer.

**Upgrading from LlamaLan** (the old name): run `Install-LlamaShare.ps1` without `-InstallDir`, or with the same `-InstallDir` as before. Models, settings and keys carry over, and the old shortcut and firewall rule are replaced. Open the newly printed GUI link once. If you had added the client to Claude under the old name, run `claude mcp remove --scope user llama-lan`, then set it up again.

### Run as a Windows service

Answer Y to the service question, or skip the questions about it:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-LlamaShare.ps1 -AutoStart Service -InstallDir D:\LlamaShare
```

- **Install folder:** the default is `%LOCALAPPDATA%\LlamaShare`. It holds the programs, `data` and the `.env` file the service reads its keys from. To turn an existing install into a service, give its folder.
- **Start and stop:** the service is named `LlamaShare`. It starts shortly after Windows, and Windows restarts it after a crash. The account that installed it can use `Start-Service LlamaShare` and `Stop-Service LlamaShare` without administrator rights. **Quit manager** in the GUI stops it too.
- **Account:** it runs as `NT SERVICE\LlamaShare`, a Windows-managed account without a password or administrator rights. The installer gives it access to the install folder, the models folder and the models already in the list. To add a model from another folder in the GUI, first allow it to read that folder: `icacls "D:\other" /grant "NT SERVICE\LlamaShare:(OI)(CI)RX"`. Mapped network drives do not work in a service.
- **Undo:** run the installer again and answer N, or use `-Uninstall`.

## 2. Open the GUI

Open the printed link, `http://SERVER:8081/#token=...`, on any computer on the network. Without security it is just `http://SERVER:8081/`.

- **Add a model:** paste a Hugging Face address, or browse to a `.gguf` file already on the server.
- **Settings:** context length, temperature and about 30 other values for each model. Saving applies them at once and leaves other models running. While a model is loaded, its card shows the values llama-server reports back.
- **Other names:** give the small model the name `chores`, for example, and use that name in clients.
- **Server:** how many models may be loaded together, a Hugging Face token, the log, and restart. **Stop** only stops the model server. **Quit manager** stops everything, including the GUI; start it again on the server with `Start-LlamaShare.cmd` in the install folder.

A client can send its own temperature with a request, and that wins over the saved one.

## 3. Use it next to Claude

On the PC where you use Claude (Python 3.8 or newer; type `python3` on Mac and Linux):

```powershell
python .\client\llama_share_client.py setup http://SERVER:8080
```

It asks for the API key (GUI, **Connect**; add `--no-key` if the server runs without security) and prints ready-made commands for both options below. It does not change any Claude setting itself.

**A. Local models as a tool inside your normal Claude.** Claude keeps its own model and login, and can hand chores to a local model. Run the printed command:

```
claude mcp add --scope user llama-share -- <python> <path>\llama_share_client.py mcp
```

This adds one entry to your Claude Code configuration; undo it with `claude mcp remove --scope user llama-share`. For the Claude Desktop app, paste the printed JSON under Settings > Developer > Edit Config, then restart the app. Then ask, for example, "use the local model small to summarise this text". What Claude passes to the tool goes to your server.

**B. A separate Claude Code session on a local model.** Your normal `claude` command is not affected:

```powershell
python .\client\llama_share_client.py claude --model heavy --fast small
```

It has its own configuration folder (`~/.llama-share/claude-config`) and starts without your gateway address, tokens or login, so none of them reach the LAN server. Your plugins and personal CLAUDE.md are not loaded there. Give the model a context length of at least 32768. Small models handle Claude Code's tools poorly, and Anthropic does not support running Claude Code on other models.

**Other programs:** OpenAI style `http://SERVER:8080/v1`, Anthropic style `http://SERVER:8080`, with the API key (none is needed without security).

## Security

- There are two secrets. The **API key** lets programs use the models. The **admin token** controls the GUI: downloads, folder browsing (folder names and `.gguf` files only), start and stop. Do not share the admin link.
- **Without security** both secrets are off. Everyone who can reach the ports can use the models, change settings, download and delete models in the models folder, read the log and stop the server. A website open in a browser on your network may also be able to send requests to the model port. Only choose this on a network where you trust every device, and keep the firewall rule.
- To change the choice, run the installer again and answer differently, or pass `-Security On` or `-Security Off`. The token and key are kept, so turning security on again brings back the same ones.
- Both secrets are in `.env` in the install folder, as `LLAMA_SHARE_ADMIN_TOKEN` and `LLAMA_SHARE_API_KEY`. Only your account, administrators, Windows itself and the service can read it, and git ignores it. To replace them, run the installer again and choose new keys, or pass `-Keys Regenerate`. Installs that kept them in `data\config.json` are moved to `.env` by the next installer run.
- The firewall rule only admits the local subnet. Traffic is plain HTTP, so someone who can read your network traffic could read prompts and keys. Use it on a network you trust, never forward the ports to the internet, and use a VPN from outside.
- The GUI refuses requests from other websites and unknown host names. If you reach the server under another DNS name, add it to `allowedHosts` in `data\config.json` and restart.

## If something is wrong

- **Cannot connect from the PC:** check that both machines are on the same subnet and that a VPN on the PC allows local network traffic. Test with `Test-NetConnection SERVER -Port 8080`.
- **The chat page on port 8080 stopped working after the server got a new IP address:** press Restart under **Server**.
- **A model fails to load:** see **Server > Log**. Usually memory is short: lower the context length or GPU layers.
- **Logs and settings:** `data` in the install folder. For a service, see `service.log` there too. Start by hand with `Start-LlamaShare.cmd`.
