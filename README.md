<div align="center">

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/demo-poster.png">
  <img src="docs/demo.gif" width="800" alt="The anchor in the menu bar opens a panel of projects. One is started and its icon lights up, its port is changed, then the Running tab shows everything on the Mac, and Stop all turns it off.">
</picture>

# Eskeleh

**Every project at its own pier.** ⚓️<br>
Start, pause and stop your local and Docker projects from the menu bar.

[![ci](https://github.com/mahtifarahani/Eskeleh/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mahtifarahani/Eskeleh/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/mahtifarahani/Eskeleh?color=e8731a)](https://github.com/mahtifarahani/Eskeleh/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14+-111111?logo=apple)](#-install)
[![Swift](https://img.shields.io/badge/Swift-native-e8731a?logo=swift&logoColor=white)](Package.swift)

### [⬇ Download for Mac](https://github.com/mahtifarahani/Eskeleh/releases/latest/download/Eskeleh.zip)

[Install](#-install) · [What it finds](#-what-it-finds) · [Ports](#-ports) · [Limits](#-limits) · [Work on it](#-work-on-it)

</div>

**Eskeleh** (اسکله) is Persian for a pier. Point it at the folder where your projects live, and each one gets a place:
what it is, whether it is running, on which port, and a button to start or stop it.

- 🚢 **One list for everything.** Dev scripts and compose files, each with the project's own icon. What runs is in
  colour, what doesn't is grey.
- 🔌 **Another port, without editing files.** Type it and restart. When a port is taken, Eskeleh says by what and
  offers a free one.
- 👀 **What else is running?** The Running tab shows every server and container on the Mac, also the ones you started
  in a terminal and forgot.
- 🧹 **Stop all**, for a whole section at once.
- 🔒 **Nothing leaves your Mac.** No account, no telemetry, and your projects' files are only read.

<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/panel-dark.png">
  <img src="docs/panel-light.png" width="270" alt="Projects tab: running projects in colour, the others in grey">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/details-dark.png">
  <img src="docs/details-light.png" width="270" alt="A project's details: folder, command, containers and port">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/running-dark.png">
  <img src="docs/running-light.png" width="270" alt="Running tab: your projects, other servers and Docker containers">
</picture>

</div>

## 🚀 Install

```bash
curl -fsSL https://raw.githubusercontent.com/mahtifarahani/Eskeleh/main/install.sh | sh
```

Then click the anchor in the menu bar. It looks in `~/Projects`; choose another folder in settings. The same command
updates it later. [install.sh](install.sh) is short, if you want to read it first.

**Prefer to download?** Get [Eskeleh.zip](https://github.com/mahtifarahani/Eskeleh/releases/latest/download/Eskeleh.zip),
open it and move **Eskeleh** to Applications. macOS blocks it the first time, because the app is not notarized by Apple:
go to **System Settings → Privacy & Security** and click **Open Anyway**.

To remove it, quit it and delete `Eskeleh.app` and `~/Library/Application Support/Eskeleh`.

It needs macOS 14 or newer, on Apple silicon or Intel. Docker is optional; OrbStack and Docker Desktop both provide it.

Or build it yourself, with Xcode installed:

```bash
git clone https://github.com/mahtifarahani/Eskeleh.git
cd Eskeleh && ./scripts/build-app.sh --install
```

## 🔎 What it finds

Every folder directly inside your projects folder is one project. Eskeleh looks up to three levels deep in it:

| | Starts with |
|---|---|
| **JavaScript** | `dev`, `start:dev`, `serve` and similar scripts, with npm, pnpm, yarn or bun |
| **Docker** | each `compose.yaml` or `docker-compose*.yml` |
| **Go, Rust** | `go run`, `cargo run` |
| **Python, PHP** | Django's `manage.py runserver`, Laravel's `artisan serve` |

In a monorepo you can pick any of the apps, and run several of them side by side.

## 🔌 Ports

| Project | How the port is changed |
|---|---|
| Next.js, Vite, React Router, Expo, Storybook | `--port` is added to the command |
| NestJS, Node, Go | the variable the code reads, such as `PORT`, `APP_PORT` or `HTTP_ADDR` |
| Docker Compose | an override file, kept outside your project |
| A script that starts several apps at once | not possible; start one of the apps instead |

## 🚧 Limits

- **Pause keeps the port.** The process is frozen, not gone. Stop it to free the port.
- **Stop is only stop.** Containers are stopped, never removed, and their data stays.
- **Quitting Eskeleh stops nothing.** Your projects keep running, and it finds them again.
- **No output for what it didn't start.** The last lines are shown only for containers and for projects Eskeleh started.

## 🔨 Work on it

```bash
swift run Eskeleh --demo   # sample data, touches nothing
swift test                 # starts and stops its own small servers and containers
```

---

<div align="center">

Icons by [Tabler](https://tabler.io/icons), MIT.

</div>
