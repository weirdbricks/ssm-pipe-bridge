# AGENTS.md

Guidance for AI agents working in this repository.

## What this project is

`ssm-pipe-bridge` is the target-side half of a byte pipe over an AWS SSM
session: it spawns a command with real pipes and pumps both directions framed,
so a byte-oriented protocol (rsync's) survives the agent's terminal layer. It is
a standalone shard because two consumers need it: krikri's bridge plugin and the
rsync transport for SSM. The workspace plan at `../OPENRSYNC_PLAN.md` (Phase 6,
shard layout) is where this shard's role is decided; read it before changing
what the framing does.

This shard is a copy of the two files krikri used to own
(`src/krikri/ssm_pipe_bridge.cr`, `src/krikri/ssm_pipe_frame.cr`). **krikri still
has its own copy**: do not delete or edit krikri's, and do not "sync" one into
the other by hand. When krikri switches to this shard, that switch happens in
krikri, by tag.

## Hard rules

- **The two directions are framed differently, on purpose.** Client to bridge:
  a 4-byte big-endian length and that many bytes, no pad, zero length means end
  of input. Bridge to client: the same length and payload, then ASCII pad, so
  no high byte can sit in the last three bytes of the write. The pad exists
  because the real agent truncates such a tail; see `SsmPipeFrame` for the
  measurement. Never "simplify" one direction into the other.
- **A write is a frame and a flush.** One `write` plus one `flush` per frame, or
  the agent can split or coalesce them and the hardware observation no longer
  holds.
- **The child's stderr never shares the protocol stream.** It goes to the file
  named by `SSM_PIPE_STDERR` (falling back to the legacy
  `KRIKRI_SSM_PIPE_STDERR`), created `0600`; otherwise to the null device. A
  file that cannot be opened (missing or unwritable directory) falls back to
  the null device rather than taking the run down. Losing it entirely is the
  price of not corrupting the stream, and the protocol's own errors reach the
  client either way.
- **A length from the wire is bounded before it allocates.** The decoder refuses
  a frame beyond `MAX_PAYLOAD`; the input pump closes the child instead of
  allocating a full `UInt32` of payload that may never arrive.
- **Statuses are ssh's.** The child's exit status is the result; a signaled
  child reports `128 + signal`; a missing program is 127, an unexecutable one
  126, and no argv at all is 64.
- **A dead session cannot hang the bridge.** When writing to the session
  fails, the child is killed and reaped before `run` returns (`128 + SIGKILL`):
  the session is gone, so its status cannot be delivered anyway, and waiting
  on a child blocked writing to the dead pipe would hang the runner.
- **No `# ameba:disable`, no exclusions.** The hook enforces this.

## Commands

```sh
shards install                        # once per clone
make -C lib/ameba                     # builds lib/ameba/bin/ameba, once
crystal run spec/all_spec.cr          # the suite (minitest fork)
shards build                          # bin/ssm-pipe-bridge, the target binary
crystal run spec/all_spec.cr -- --seed 42
lib/ameba/bin/ameba --no-color        # must be fully clean
crystal tool format --check src spec
```

Tests use `weirdbricks/minitest.cr` (`v1.8.2-weirdbricks.1`, bumped together
with krikri), **not** std `Spec`. minitest registers tests in-process and runs
them from an `at_exit` hook, so a new spec file has to be required from
`spec/all_spec.cr`.

The suite spawns `/bin/sh` as the worker, so it needs no pty, no agent and no
network, and it builds `src/cli.cr` once per run to exercise the shipped
binary as a subprocess. A test that needs a real SSM session does not belong
here.

## Gates

`git config core.hooksPath .githooks` enables the pre-commit hook: a
`crystal tool format --check src spec` that reports no drift, ameba over the
whole repo, and a warning-free `crystal build --no-codegen` of
`src/ssm_pipe_bridge.cr`, `src/cli.cr` and `spec/all_spec.cr`. No exclusions, no inline
`# ameba:disable`, deprecations included.

## Divergences from krikri's copy

- Modules are top-level `SsmPipeBridge` and `SsmPipeFrame`, not
  `Krikri::SsmPipeBridge` / `Krikri::SsmPipeFrame`.
- Diagnostics say `ssm-pipe-bridge: ...`, not `krikri-ssm-pipe: ...`.
- `SSM_PIPE_STDERR` is the name for the stderr file; the krikri name is still
  read because krikri's runner script exports it.
- Two `return nil if ...` became `return if ...`, and the files are formatted
  by this repo's gate; the behaviour is identical.
- This shard has since gained fixes krikri's copy does not have: a
  linear-time decoder, a reused frame buffer in the output pump, the
  stderr-file fallback, and kill-and-reap teardown when the session dies.

When krikri switches, the runner script has to export `SSM_PIPE_STDERR` (or keep
working through the legacy fallback, which is why it is still read).
