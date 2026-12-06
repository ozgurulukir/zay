-- plugin.lua — Git Tools manifest
return {
  name = "git-tools",
  version = "1.0.0",
  author = "Zay",
  description = "Inspect git status, diff, log, branch, and create commits",
  license = "MIT",
  permissions = {
    -- require_others is advisory pending enforcement (T3).
    require_others = false,
    -- git_add/git_commit mutate the index/history (and run repo hooks), so
    -- they are gated behind allow_os_execute like shell execution (#771).
    allow_os_execute = true,
  },
}
