"""What the board's buttons do, one module per area.

Every request that changes something lands here: starting and parking sessions,
work from a prompt, device runs, the gate, the build queue, the account and the
board's own preferences. Each action validates what the page sent before it
creates a process, and refuses with an `ActionError` the page can show.
"""
