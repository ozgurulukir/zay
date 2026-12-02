return {
  name = "hello-world",
  version = "1.0.0",
  description = "Example plugin",
  permissions = { "read:workspace" },
  resources = { max_memory_mb = 64, max_wall_clock_ms = 5000 },
}
