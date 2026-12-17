# Single entry point for the spec suite.
#
# minitest registers tests in-process and runs them from an `at_exit` hook, so
# one file has to require every spec: add a require here when adding a spec.
require "./spec_helper"
require "./frame_spec"
require "./bridge_spec"
require "./cli_spec"
