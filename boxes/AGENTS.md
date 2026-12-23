# boxes

Read the [charter](docs/charter.md) before design decisions and the [roadmap](docs/roadmap.md) before starting work. Open work is in [TODO.md](TODO.md). Also see the [architecture](docs/architecture.md), [development guide](docs/development.md), [image design](docs/rfc/BOX-1-alpine-image.md) and [lifecycle design](docs/rfc/BOX-5-lifecycle.md).

## Layout

- `bin/boxes`: the entry point; `bin/boxes.xsh` dispatches to `lib/`.
- `lib/options.xsh`: the one declaration of every command; parsing and help both come from it.
- `lib/engine.xsh`: environments, and the operations that change them and recover from interruption.
- `lib/sessions.xsh`: the tmux servers that jobs and interactive sessions run in.
- `lib/containers.xsh`: the containers that environments can run in, on the ctrs engine.
- `lib/limits.xsh`: the time and output limits of a command in a native environment.
- `lib/copies.xsh`: copying a workspace, and noticing that it changed meanwhile.
- `lib/remote.xsh`: running boxes on another machine over SSH.
- `templates/`: one file for each way to make an environment.
- `tools/setup.xsh`, `tools/tasks.xsh`: toolchain setup and the repository's tasks, run by Buildlib.
- `bootstrap/`: Buildlib's task entry, copied verbatim, and its lock. Never edit either by hand.
- `sources.lock.json`, `tools.lock.json`: upstream and owned tool pins.
- `tests/`: `*_test.xsh`, all offline.

## Rules

- Every tool comes from a lock through `make setup`. No Homebrew, no reliance on a tool found on `PATH`.
- XSH for logic, POSIX `sh` only to reach the pinned runtime.
- `make check` never contacts a host. Run it before reporting a change done.
- Change Google Cloud resources only through IaC's cloud engine, from the IaC checkout. They are declared in its `inventory/cloud/boxes.toml`, and its `docs/cloud-engine.md` describes how to sign in and make changes. Never use `gcloud` here: its default configuration holds a work login.
- Do not copy code, configuration or credentials from Box2. See [provenance](docs/charter.md#provenance).
- Help lists only commands that work.
