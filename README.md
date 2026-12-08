# ssm-pipe-bridge

The target-side half of a byte pipe over an [AWS SSM][ssm] session.

It exists because a session's stdin and stdout are a pty, and a byte-oriented
protocol cannot run over one:

- the terminal layer mangles the bytes, and
- the agent's output path holds back the tail of a chunk when that tail starts
  with a high byte (`>= 0x80`) and is at most three bytes long, and loses it at
  end of stream. Observed against a real agent: the four-byte message
  `38 bf 09 6b` arrived as the single byte `38`, and a held `bf 42` reappeared
  prefixed to the next write two seconds later. rsync's handshake messages are
  exactly that size, so an uncompressed byte pipe deadlocks.

So the bridge runs as the session's command, spawns the real worker with pipes,
and pumps both directions framed.

## The two directions are not framed alike

The client sends **unpadded** frames, because only the agent's *output* path
truncates:

    4-byte big-endian length | payload        (a zero length closes stdin)

A zero-length frame is how end of input is signalled at all: a raw-mode pty has
no EOF to send, and a worker that waits for its stdin to close would hang.

The bridge sends **padded** frames, so no vulnerable byte can sit at the end of
a write:

    4-byte big-endian length | payload | ASCII pad

Both sides are in `SsmPipeFrame`: `encode`/`Decoder` for the padded direction,
and the bridge's own reader for the unpadded one. The pad is at least
`MIN_PAD` bytes and grows for tiny payloads, so a vulnerable payload always
sits behind further ASCII bytes.

`SsmPipeFrame::Decoder` strips the pad and hands back whole payloads however the
stream is cut into pushes.

## Usage

As a library:

```crystal
require "ssm-pipe-bridge"

status = SsmPipeBridge.run(["rsync", "--server", "--sender", ".", "/srv/src/"],
  input, output)
```

As the binary a session runs, which is what a transport uploads to the target:

```sh
shards build                       # bin/ssm-pipe-bridge
bin/ssm-pipe-bridge rsync --server --sender . /srv/src/
```

`run` takes the argv to spawn and the two streams to pump, so a spec needs no
pty. It returns the child's exit status; a child killed by a signal reports
`128 + signal`, so a caller sees ssh-like statuses.

Two environment variables are read at start:

| Variable | Meaning |
|---|---|
| `SSM_PIPE_STDERR` | where the child's stderr goes (created `0600`, because it can carry remote errors with file names in them) |
| `KRIKRI_SSM_PIPE_STDERR` | the legacy name krikri's runner script exports; still read, and only used when `SSM_PIPE_STDERR` is unset |

Without either, the child's stderr goes to the null device: it must never share
the protocol stream, and the protocol's own errors reach the client anyway.

`run(["--probe"])` answers 0 without spawning anything, which is what a runner
script can use to catch a loader or exec-format failure before it announces the
start marker.

## Commands

```sh
shards install                        # once per clone
make -C lib/ameba                     # builds lib/ameba/bin/ameba, once
crystal run spec/all_spec.cr          # the suite (minitest fork, not std Spec)
shards build                          # bin/ssm-pipe-bridge
lib/ameba/bin/ameba --no-color        # lint: must be fully clean
crystal tool format --check src spec  # format gate
```

Specs use `weirdbricks/minitest.cr` (`v1.8.2-weirdbricks.1`, bumped together
with krikri). `spec/all_spec.cr` is the single entry point: minitest runs from
an `at_exit` hook, so a new spec file has to be required there.

Every commit must have the formatter clean, ameba clean (no exclusions, no
inline `# ameba:disable`) and be compiler-warning-free, deprecations included.
A pre-commit hook enforces all three; enable it once with
`git config core.hooksPath .githooks`.

## License

ISC; see `LICENSE` and `NOTICE`. The code was written for
[krikri-playbook][krikri] and is relicensed here so that krikri and the rsync
transport can share one implementation.

[ssm]: https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager.html
[krikri]: https://github.com/weirdbricks/krikri
