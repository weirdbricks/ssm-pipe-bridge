require "./ssm_pipe_bridge"

# The binary a session runs: the bridge takes the command to spawn as its own
# argv and pumps framed bytes between it and the session.
status = SsmPipeBridge.run(ARGV)
exit(status)
