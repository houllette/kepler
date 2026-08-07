# Kepler

A passive, deterministic observation library for Elixir apps. You declare the
conditions you care about inline, in your own application; when one becomes
true, Kepler fires a structured event at a webhook. That's the whole product —
no service to run, no database of its own, no web layer to expose. Kepler is a
dependency your app embeds, and it runs inside your app's own supervision
tree.

## Installation

Add `kepler` to your deps in `mix.exs`:

```elixir
def deps do
  [
    {:kepler, "~> 0.1.0"}
  ]
end
```

Kepler starts its own supervisor (`Kepler.Application`) automatically once
it's in your dependency tree — nothing to add to your own supervision tree.

## Development

```sh
mix deps.get     # install deps
mix test         # run the test suite
mix precommit    # everything CI checks — run this before you think you're done
```

`mix precommit` bundles formatting, Credo, the compile-time dependency check,
dependency audits, docs generation, and the test suite into one alias; a green
`precommit` means a green PR. See `AGENTS.md` for the full command list and
project conventions.

## Agent tooling

This repo ships [Tidewave](https://tidewave.ai) wired up for local
development, so an agent can talk to a running Kepler instance instead of
just reasoning about the source:

```sh
mix tidewave
```

That starts a Bandit server on `localhost:4000` serving the Tidewave MCP
endpoint. `.mcp.json` at the repo root points Claude Code at it — approve it
in an interactive session and `/mcp` will confirm the connection. The server
only answers while `mix tidewave` is running.
