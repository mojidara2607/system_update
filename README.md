# 🚀 Winget Pulse - Windows Package & Update Manager

An ultra-modern, universal web dashboard to scan, monitor, and upgrade all Windows packages via **Windows Package Manager (Winget)**.

Designed to run **out-of-the-box on ANY Windows 10 or 11 PC** with zero external dependencies, while also functioning seamlessly within **WAMP / Apache / PHP** environments!

---

## ✨ Features

- 🔍 **Live System Scan**: Discovers all available updates and installed packages with one click.
- 🛡️ **Intelligent Privilege Separation**:
  - **Normal / User Scope**: Applications (like Cursor, VS Code User, Slack, Postman, Opera, Notion) that update immediately without elevation prompts.
  - **Administrator Scope**: System software (Visual C++, .NET SDKs, Git, Node, Docker, WSL, system drivers) clearly badged with a dedicated **Elevated Update** workflow.
- ⚡ **Dual Execution Modes**:
  - **One-Click Web Upgrade**: Direct trigger with real-time status and progress bar.
  - **One-Click Admin BAT**: Downloadable `.bat` script for the admin apps of the last scan; elevates via Windows UAC.
- 📟 **Embedded Live Console**: Live terminal stream of the Winget CLI output with color-coded success/failure lines.
- 🎨 **World-Class UI**:
  - Dark / Light mode toggle
  - Glassmorphic panels with Tailwind CSS
  - Lucide vector icons
  - Instant search and filtering
  - Audible completion chimes (Web Audio API)
- 🌐 **100% Universal Compatibility**:
  - Run via built-in PowerShell HTTP server (`run.bat`) on ANY Windows machine without installing PHP or Node.
  - Run inside **WAMP / Apache** by browsing to `http://localhost/Freelance/vivek/system_update/`.

---

## 🚀 How to Run on Any Windows PC

### Method 1: Universal 1-Click Runner (No Setup Required)
1. Copy or extract the `system_update` folder to any Windows 10/11 computer.
2. Double-click **`run.bat`**.
3. It automatically starts the lightweight local server and opens your default browser at `http://localhost:4321`.

### Method 2: Running via WAMP / Apache
1. Place this folder inside your WAMP `www` directory (e.g. `D:\wamp\www\Freelance\vivek\system_update`).
2. Make sure WampServer is running.
3. Open your browser and navigate to:
   ```
   http://localhost/Freelance/vivek/system_update/
   ```

---

## 📁 Project Structure

```
system_update/
├── index.html              # Dashboard page
├── index.php               # Entry point for WAMP / Apache
├── api.php                 # API for Apache and the PHP server
├── router.php              # Router for the PHP built-in server
├── server.ps1              # Web server for PCs without PHP (same API)
├── run.bat                 # 1-click launcher
├── assets/                 # Styles and scripts of the page
├── scripts/
│   ├── start.ps1           # Used by run.bat: picks PHP or server.ps1 and a free port
│   ├── common.ps1          # Shared rules: winget output, exit codes, status, windows
│   ├── check_updates.ps1   # Scans winget and reads each app's real install scope
│   ├── launch.ps1          # Moves a job onto the desktop and asks for UAC
│   ├── update_worker.ps1   # Runs the updates in a visible window
│   └── elevate_worker.bat  # Manual helper: update admin apps without the page
├── tests/                  # Safe tests with a fake winget (nothing is installed)
└── runtime/                # Status, logs and cache (auto-generated)
```

---

## ⚙️ How an update runs

1. The page calls the API. The API only writes a job file; it never runs winget itself.
2. `launch.ps1` opens a window on your desktop. Under WAMP, Apache is a Windows *service*
   (SYSTEM, session 0) that cannot show windows or UAC prompts, so the job is handed to the
   signed-in user with a one-time scheduled task that is removed right after it starts.
3. Admin apps show one UAC prompt. Click **Yes**.
4. `update_worker.ps1` updates one app at a time and reports a heartbeat every few seconds.
   A closed window or an unanswered prompt is released automatically, never stuck.

Good to know:

- **Open apps** can refuse to update. The page then shows "App is open": close it and retry.
- **Wampserver** is not part of *Update All*, because it would stop this dashboard mid-update.
- Checksums are never bypassed.
- Problems are explained in the results panel; technical details are in `runtime\debug.log`.

## ✅ Tests

```
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_server_tests.ps1
```

---

## 🔒 Security

- The API answers only this PC, under a local host name, and changes need a custom header,
  so other websites cannot start updates.
- Package IDs are validated and passed in a file, never inside a command line.
- Administrator work always goes through the normal Windows UAC prompt.

---

## 👤 Author
Developed for **Vivek** & transferable to any client Windows system.
