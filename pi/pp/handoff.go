package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

func handoff(args []string, stderr io.Writer) (worktree string, resultErr error) {
	s, err := parseSource(args[0])
	if err != nil {
		return "", err
	}
	r := remote{User: s.User, Host: s.Host}
	remoteHome, err := r.home()
	if err != nil {
		return "", err
	}
	localHome, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	var rawDestination *string
	if len(args) == 2 {
		rawDestination = &args[1]
	}
	d, err := resolveDestination(s, rawDestination, remoteHome, localHome)
	if err != nil {
		return "", err
	}
	location, err := resolveSource(r, s, remoteHome)
	if err != nil {
		return "", err
	}
	if r.local() {
		sourcePath, sourceErr := filepath.EvalSymlinks(location.Repository)
		destinationPath, destinationErr := filepath.EvalSymlinks(d.Path)
		if sourceErr == nil && destinationErr == nil && sourcePath == destinationPath {
			return "", fmt.Errorf("source and destination repository must differ")
		}
	}

	destinationExists := pathExists(d.Path)
	cloneExisted := false
	if destinationExists {
		cloneExisted = runLocal(nil, nil, "git", "-C", d.Path, "rev-parse", "--git-dir") == nil
	}
	if !cloneExisted {
		fmt.Fprintf(stderr, "pp: cloning %s into %s\n", r.repositoryURL(location.Repository), d.Path)
		if err := os.MkdirAll(filepath.Dir(d.Path), 0o755); err != nil {
			return "", err
		}
	}
	createdClone := !destinationExists
	defer func() {
		if resultErr == nil && createdClone {
			createdClone = false
		}
		if resultErr != nil && createdClone {
			if cleanupErr := os.RemoveAll(d.Path); cleanupErr != nil {
				resultErr = errors.Join(resultErr, fmt.Errorf("remove incomplete clone: %w", cleanupErr))
			}
		}
	}()
	if !cloneExisted {
		if err := runLocal(nil, stderr, "git", "clone", "--no-checkout", "--no-tags", r.repositoryURL(location.Repository), d.Path); err != nil {
			return "", err
		}
	} else if err := runLocal(nil, nil, "git", "-C", d.Path, "rev-parse", "--git-dir"); err != nil {
		return "", fmt.Errorf("destination %s is not a Git repository", d.Path)
	}

	fmt.Fprintf(stderr, "pp: fetching %s from %s\n", s.Branch, s.Host)
	if err := runLocal(nil, stderr, "git", "-C", d.Path, "fetch", "--no-tags", r.repositoryURL(location.Repository), "refs/heads/"+s.Branch); err != nil {
		return "", err
	}
	baseBytes, err := localOutput("git", "-C", d.Path, "rev-parse", "FETCH_HEAD^{commit}")
	if err != nil {
		return "", err
	}
	base := strings.TrimSpace(string(baseBytes))

	d.Name, err = chooseDestinationName(s, d, stderr)
	if err != nil {
		return "", err
	}
	worktree = filepath.Join(d.Path, "worktrees", worktreeName(d.Name))
	fmt.Fprintf(stderr, "pp: creating worktree %s at %s\n", d.Name, worktree)
	createdWorktree := true
	defer func(createdPath, branchName string) {
		if resultErr == nil || !createdWorktree {
			return
		}
		removeCmd := exec.Command("git", "-C", d.Path, "worktree", "remove", "--force", "--force", createdPath)
		removeErr := removeCmd.Run()
		if removeErr != nil {
			removeErr = os.RemoveAll(createdPath)
			if pruneErr := exec.Command("git", "-C", d.Path, "worktree", "prune").Run(); removeErr == nil {
				removeErr = pruneErr
			}
		}
		branchErr := exec.Command("git", "-C", d.Path, "branch", "-D", branchName).Run()
		if removeErr != nil || branchErr != nil {
			resultErr = errors.Join(resultErr, fmt.Errorf("clean up worktree (remove: %v, branch: %v)", removeErr, branchErr))
		}
	}(worktree, d.Name)
	if err := runLocal(nil, stderr, "git", "-C", d.Path, "worktree", "add", "-b", d.Name, worktree, base); err != nil {
		return "", err
	}

	fmt.Fprintln(stderr, "pp: transferring tracked changes")
	diff, err := r.output("git", "-C", location.Worktree, "diff", "--binary", "--no-ext-diff", base, "--")
	if err != nil {
		return "", fmt.Errorf("diff source worktree: %w", err)
	}
	if len(diff) > 0 {
		if err := runLocal(bytes.NewReader(diff), stderr, "git", "-C", worktree, "apply", "--binary", "--whitespace=nowarn", "-"); err != nil {
			return "", fmt.Errorf("apply source changes: %w", err)
		}
	}

	fmt.Fprintln(stderr, "pp: transferring untracked files")
	untracked, err := r.output("git", "-C", location.Worktree, "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return "", fmt.Errorf("list untracked files: %w", err)
	}
	if err := transferFiles(r, location.Worktree, worktree, untracked); err != nil {
		return "", err
	}

	fmt.Fprintln(stderr, "pp: copying sessions")
	if err := copySessions(r, remoteHome, location.Worktree, worktree, expandRemotePath(s.Path, remoteHome)); err != nil {
		return "", err
	}
	fmt.Fprintf(stderr, "pp: ready at %s on branch %s\n", worktree, d.Name)
	return worktree, nil
}

var openTTY = func() (io.ReadWriteCloser, error) {
	return os.OpenFile("/dev/tty", os.O_RDWR, 0)
}

func chooseDestinationName(s source, d destination, stderr io.Writer) (string, error) {
	base := d.Name
	candidate := firstAvailableName(d.Path, base)
	if candidate == base {
		return base, nil
	}
	tty, err := openTTY()
	if err != nil {
		return "", fmt.Errorf("%s is already in use and no TTY is available; run %s", base, explicitDestinationCommand(s, destination{Path: d.Path, Name: candidate}))
	}
	defer tty.Close()
	fmt.Fprintf(tty, "pp: %s is already in use; use %s instead? [y/N] ", base, candidate)
	answer, err := readLine(tty)
	if err != nil {
		return "", err
	}
	answer = strings.ToLower(strings.TrimSpace(answer))
	if answer != "y" && answer != "yes" {
		return "", fmt.Errorf("destination name declined; run %s", explicitDestinationCommand(s, destination{Path: d.Path, Name: candidate}))
	}
	fmt.Fprintf(stderr, "pp: using destination name %s\n", candidate)
	return candidate, nil
}

func readLine(r io.Reader) (string, error) {
	var line []byte
	buffer := make([]byte, 1)
	for {
		n, err := r.Read(buffer)
		if n > 0 {
			if buffer[0] == '\n' {
				return string(line), nil
			}
			line = append(line, buffer[0])
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return string(line), nil
			}
			return "", err
		}
	}
}

func firstAvailableName(repository, base string) string {
	for number := 1; ; number++ {
		candidate := base
		if number > 1 {
			candidate = base + "-" + strconv.Itoa(number)
		}
		if nameAvailable(repository, candidate) {
			return candidate
		}
	}
}

func nameAvailable(repository, name string) bool {
	if pathExists(filepath.Join(repository, "worktrees", worktreeName(name))) {
		return false
	}
	if !pathExists(repository) {
		return true
	}
	cmd := exec.Command("git", "-C", repository, "show-ref", "--verify", "--quiet", "refs/heads/"+name)
	return cmd.Run() != nil
}

func pathExists(name string) bool {
	_, err := os.Lstat(name)
	return err == nil
}

func runLocal(stdin io.Reader, stderr io.Writer, name string, args ...string) error {
	cmd := exec.Command(name, args...)
	cmd.Stdin = stdin
	cmd.Stderr = stderr
	return cmd.Run()
}

func localOutput(name string, args ...string) ([]byte, error) {
	cmd := exec.Command(name, args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return nil, commandError(cmd, stderr.Bytes(), err)
	}
	return out, nil
}

func transferFiles(r remote, sourceWorktree, destinationWorktree string, input []byte) error {
	args := []string{"-a", "--from0", "--files-from=-", "--protect-args"}
	if !r.local() {
		args = append(args, "-e", "ssh")
	}
	args = append(args, r.rsyncSource(sourceWorktree), destinationWorktree+string(filepath.Separator))
	cmd := exec.Command("rsync", args...)
	cmd.Stdin = bytes.NewReader(input)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("transfer untracked files: %w", commandError(cmd, stderr.Bytes(), err))
	}
	return nil
}

func copyRegularFile(source, destination string, info fs.FileInfo) error {
	if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
		return err
	}
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	output, err := os.OpenFile(destination, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, info.Mode().Perm())
	if err != nil {
		return err
	}
	_, copyErr := io.Copy(output, input)
	closeErr := output.Close()
	if copyErr != nil {
		return copyErr
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Chtimes(destination, info.ModTime(), info.ModTime())
}
