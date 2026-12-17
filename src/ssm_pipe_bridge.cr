require "process"
require "./ssm_pipe_bridge/frame"
require "./ssm_pipe_bridge/bridge"

# The target-side half of a byte pipe that runs over an SSM session.
#
# A session's stdin/stdout are a pty, and a byte-oriented protocol such as
# rsync's cannot run over one: the terminal layer mangles it and the agent's
# output path drops the tail of a chunk that starts with a high byte. This
# shard therefore spawns the command with real pipes and pumps both directions,
# framing the output so no vulnerable byte can sit at the end of a write, and
# framing the input so an end of stream can be signalled at all.
#
# It is one small shard rather than part of a consumer because two of them need
# it: krikri's bridge plugin and the rsync transport for SSM.
module SsmPipeBridge
  VERSION = "0.1.3"
end
