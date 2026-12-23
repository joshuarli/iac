# Boxes charter

Boxes gives one person durable remote development environments that cost nothing to keep and are almost invisible when they work.

## Owns

- Development environments and their lifecycle: create, list, run, attach, save, copy, stop, start, remove.
- The `boxes` command, for people and for agents.
- The control host's image, until IaC takes over the host. Google Cloud resources are owned by IaC.
- Small, bounded XSH work on the control host, such as ports, fixtures and maintenance (owner, 2026-12-22). Compilers, large builds and performance measurements stay on Threadripper, and running the host comes first.

## Refuses

- A web application, HTTP API, custom RPC protocol or network daemon of its own.
- Multiple users, sign-in, sharing and enterprise integrations.
- Warm pools, Redis and any paid resource that is on by default.
- Desktop streaming.
- Work another project already owns. [Architecture](architecture.md#owners) lists the owners.

## Guarantees

These bind every lifecycle command as it is added:

- Removing or stopping an environment never discards unsaved work without an explicit flag that says so.
- A failed save leaves the previous good save in place and restorable.
- Synchronizing a checkout stops on divergence instead of choosing a side.
- Repeating an interrupted command finishes or undoes it; no manual repair is needed.
- A command never runs with weaker isolation than its template requires.
- Commands that only read never start, wake or change an environment.
- A dropped connection never ends the session running on the host.

## References

Box2 informs the requirements for correctness, continuity, recovery and latency. InstaBox informs command-line ergonomics, machine lifecycle and what agents need. Neither dictates the implementation.

## Provenance

Box2 is work-related. It informs which behavior matters and how a repository like this is organized, and nothing more. No Box2 code, configuration, prose, credentials or internal names enter this repository. Reusing any of its source needs permission from its owner first.
