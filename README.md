<img src="docs/icon.png" width="96" alt="">

# Eskeleh

A macOS menu bar app that lists every project in a folder and lets you start, pause and stop each one, locally or with Docker / OrbStack. *Eskeleh* (اسکله) is Persian for a pier.

<img src="docs/projects.png" width="300" alt="Projects tab"> <img src="docs/details.png" width="300" alt="Project details"> <img src="docs/running.png" width="300" alt="Running tab">

- Finds dev scripts (npm, pnpm, yarn, bun), Go, Rust, Python and PHP servers, and compose files.
- Shows the port, folder, uptime, containers and recent output of what is running.
- Starts a project on another port without editing its files, where the project allows it.
- The Running tab shows every server and container on the Mac, including ones started elsewhere.
- Stop all, per section.
- The menu bar shows how many things are running.

## Install

Needs macOS 14 or later and Xcode.

```sh
./scripts/build-app.sh --install
```

This builds the app, copies it to `/Applications` and opens it. The projects folder is `~/Projects`; change it in settings.

## Good to know

- Pause freezes a process; its port stays taken. Stop on a Docker project stops its containers and never removes them or their data.
- Projects keep running when you quit Eskeleh.
- Scripts that start several apps at once can't be given one port. Start one of the apps instead.

## Development

```sh
swift run Eskeleh --demo   # sample data, touches nothing
swift test                 # starts and stops its own throwaway processes and containers
```

Icons by [Tabler](https://tabler.io/icons) (MIT).
