package main

import (
	"bytes"
	"context"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	completionConnectTimeout = "5"
	completionOverallTimeout = 10 * time.Second
)

var commandContext = exec.CommandContext

type remote struct {
	User       string
	Host       string
	completion bool
}

func (r remote) local() bool {
	return r.Host == "local"
}

func (r remote) target() string {
	if r.User != "" {
		return r.User + "@" + r.Host
	}
	return r.Host
}

func (r remote) command(name string, args ...string) (*exec.Cmd, context.CancelFunc) {
	if r.local() {
		return exec.Command(name, args...), func() {}
	}
	sshArgs := []string{r.target(), shellCommand(name, args...)}
	if !r.completion {
		return exec.Command("ssh", sshArgs...), func() {}
	}
	ctx, cancel := context.WithTimeout(context.Background(), completionOverallTimeout)
	sshArgs = append([]string{
		"-o", "BatchMode=yes",
		"-o", "ConnectionAttempts=1",
		"-o", "ConnectTimeout=" + completionConnectTimeout,
	}, sshArgs...)
	return commandContext(ctx, "ssh", sshArgs...), cancel
}

func (r remote) output(name string, args ...string) ([]byte, error) {
	cmd, cancel := r.command(name, args...)
	defer cancel()
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return nil, commandError(cmd, stderr.Bytes(), err)
	}
	return out, nil
}

func (r remote) succeeds(name string, args ...string) bool {
	cmd, cancel := r.command(name, args...)
	defer cancel()
	cmd.Stdout = nil
	cmd.Stderr = nil
	return cmd.Run() == nil
}

func (r remote) home() (string, error) {
	if r.local() {
		return os.UserHomeDir()
	}
	out, err := r.output("sh", "-c", `printf %s "$HOME"`)
	if err != nil {
		return "", fmt.Errorf("resolve home on %s: %w", r.Host, err)
	}
	home := strings.TrimSpace(string(out))
	if home == "" || !path.IsAbs(home) {
		return "", fmt.Errorf("remote home on %s is not absolute", r.Host)
	}
	return path.Clean(home), nil
}

func expandRemotePath(value, home string) string {
	switch {
	case value == "~":
		return path.Clean(home)
	case strings.HasPrefix(value, "~/"):
		return path.Join(home, value[2:])
	case path.IsAbs(value):
		return path.Clean(value)
	default:
		return path.Join(home, value)
	}
}

func (r remote) repositoryURL(repository string) string {
	if r.local() {
		return repository
	}
	u := &url.URL{Scheme: "ssh", Host: r.Host, Path: repository}
	if r.User != "" {
		u.User = url.User(r.User)
	}
	return u.String()
}

func (r remote) rsyncSource(directory string) string {
	if r.local() {
		return directory + "/"
	}
	return r.target() + ":."
}

// openrsync strips shell quotes from --rsync-path; encoded bytes remain inert.
func remoteRsyncPath(directory string) string {
	var command strings.Builder
	command.WriteString("IFS=;set -f;cd $(printf ")
	for _, b := range []byte(directory) {
		fmt.Fprintf(&command, `\\%03o`, b)
	}
	command.WriteString(") && exec rsync")
	return command.String()
}

func rsyncArguments(r remote, source, destination string, options ...string) []string {
	args := append([]string{}, options...)
	if !r.local() {
		args = append(args, "-e", "ssh", "--rsync-path", remoteRsyncPath(source))
	}
	return append(args, r.rsyncSource(source), destination+string(filepath.Separator))
}

type sourceLocation struct {
	Repository string
	Worktree   string
}

func resolveSource(r remote, s *source, home string) (sourceLocation, error) {
	repository := expandRemotePath(s.Path, home)
	out, err := r.output("git", "-C", repository, "rev-parse", "--show-toplevel")
	if err != nil {
		return sourceLocation{}, fmt.Errorf("resolve source repository: %w", err)
	}
	root := strings.TrimSpace(string(out))
	if root == "" {
		return sourceLocation{}, fmt.Errorf("source repository has no worktree")
	}
	location := sourceLocation{Repository: root, Worktree: root}
	out, err = r.output("git", "-C", root, "worktree", "list", "--porcelain")
	if err != nil {
		return location, fmt.Errorf("list source worktrees: %w", err)
	}
	records := strings.Split(string(out), "\n\n")
	if s.Branch == "" {
		for _, line := range strings.Split(records[0], "\n") {
			if strings.HasPrefix(line, "branch refs/heads/") {
				s.Branch = strings.TrimPrefix(line, "branch refs/heads/")
				break
			}
		}
		if s.Branch == "" {
			return location, fmt.Errorf("source repository %s has no branch checked out in its main worktree; pass SOURCE with :BRANCH", root)
		}
	}
	want := "branch refs/heads/" + s.Branch
	for _, record := range records {
		var current string
		for _, line := range strings.Split(record, "\n") {
			switch {
			case strings.HasPrefix(line, "worktree "):
				current = strings.TrimPrefix(line, "worktree ")
			case line == want && current != "":
				location.Worktree = current
				return location, nil
			}
		}
	}
	return sourceLocation{}, fmt.Errorf("source branch %q is not checked out in any worktree of %s; check it out first, for example: git -C %s worktree add WORKTREE_PATH %s", s.Branch, root, shellQuote(root), shellQuote(s.Branch))
}

func completeRemoteDirs(user, host, prefix string) ([]string, error) {
	r := remote{User: user, Host: host, completion: true}
	home, err := r.home()
	if err != nil {
		return nil, err
	}
	resolved := expandRemotePath(prefix, home)
	parent, base := path.Split(resolved)
	if strings.HasSuffix(prefix, "/") {
		parent = resolved
		base = ""
	}
	parent = path.Clean(parent)
	out, err := r.output("find", parent, "-mindepth", "1", "-maxdepth", "1", "-type", "d", "-print")
	if err != nil {
		if strings.HasSuffix(prefix, "/") {
			return nil, err
		}
		return nil, nil
	}
	var dirs []string
	for _, dir := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if dir == "" || !strings.HasPrefix(path.Base(dir), base) {
			continue
		}
		display := dir
		if prefix == "~" || strings.HasPrefix(prefix, "~/") {
			display = "~" + strings.TrimPrefix(dir, home)
		} else if !path.IsAbs(prefix) && !strings.HasPrefix(prefix, "~/") {
			rel, relErr := filepath.Rel(home, dir)
			if relErr == nil {
				display = rel
			}
		}
		dirs = append(dirs, display+"/")
	}
	sort.Strings(dirs)
	return dirs, nil
}

func commandError(cmd *exec.Cmd, stderr []byte, err error) error {
	message := strings.TrimSpace(string(stderr))
	if message != "" {
		return fmt.Errorf("%s: %s", strings.Join(cmd.Args, " "), message)
	}
	return fmt.Errorf("%s: %w", strings.Join(cmd.Args, " "), err)
}
