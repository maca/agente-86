//go:build !darwin

package main

// No system dialog exists to fall back on: a prompt that could not be shown in
// a terminal is a denial, never an approval. The chain is prompt pane (tmux) ->
// terminal pinentry -> here.
func confirmOsascript(title, body string) bool { return false }
