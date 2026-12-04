# Live GenLayer tests are tagged :live (read-only) and excluded by default:
#   GENLAYER_NODE_RPC=… ORACLE_FACTORY=… mix test --only live
ExUnit.start(exclude: [:live])
