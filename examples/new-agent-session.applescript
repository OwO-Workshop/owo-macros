-- Starts your chosen coding agent in a new iTerm2 window via AppleScript.
-- Point a Macro key at script = "examples/new-agent-session.applescript" in ~/.config/owo/macros.toml.
-- iTerm2 only; use new-agent-session.sh for OwO Mux-first detection and Ghostty / Terminal fallback.

-- Set agentCommand to any CLI agent ("claude", "codex", "agy", "opencode", "goose", "aider", etc.).
property agentCommand : "claude"
-- Full path to the starting folder, or "" for your home folder.
property theFolder : ""

if theFolder is "" then set theFolder to POSIX path of (path to home folder)
set cmd to "cd " & quoted form of theFolder & " && " & quoted form of agentCommand
tell application id "com.googlecode.iterm2"
    tell current session of (create window with default profile) to write text cmd
    activate
end tell
