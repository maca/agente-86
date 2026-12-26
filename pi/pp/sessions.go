package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

func copySessions(r remote, remoteHome, sourceWorktree, destinationWorktree, originalSource string) error {
	var sourceDirectories []string
	seen := map[string]bool{}
	canonical := filepath.Join(sourceWorktree, ".pi", "sessions")
	if r.succeeds("test", "-d", canonical) {
		sourceDirectories = append(sourceDirectories, canonical)
		seen[canonical] = true
	}
	for _, worktree := range []string{sourceWorktree, originalSource} {
		legacy := filepath.Join(remoteHome, ".pi", "agent", "sessions", legacySessionDirectory(worktree))
		if !seen[legacy] && r.succeeds("test", "-d", legacy) {
			sourceDirectories = append(sourceDirectories, legacy)
			seen[legacy] = true
		}
	}
	destinationDirectory := filepath.Join(destinationWorktree, ".pi", "sessions")
	if err := os.MkdirAll(destinationDirectory, 0o755); err != nil {
		return err
	}
	if len(sourceDirectories) > 0 {
		temporary, err := os.MkdirTemp("", "pp-sessions-")
		if err != nil {
			return err
		}
		defer os.RemoveAll(temporary)
		staging := filepath.Join(temporary, "sessions")
		if err := os.Mkdir(staging, 0o755); err != nil {
			return err
		}
		origins := map[string][]string{}
		for index, sourceDirectory := range sourceDirectories {
			storeStaging := filepath.Join(temporary, fmt.Sprintf("store-%d", index), "sessions")
			if err := os.MkdirAll(storeStaging, 0o755); err != nil {
				return err
			}
			if err := copyRemoteTree(r, sourceDirectory, storeStaging); err != nil {
				return fmt.Errorf("copy sessions from %s: %w", sourceDirectory, err)
			}
			if err := mergeSessionStore(storeStaging, sourceDirectory, staging, origins); err != nil {
				return err
			}
		}
		if err := rehomeSessions(staging, destinationDirectory, destinationWorktree, origins); err != nil {
			return err
		}
	}
	if err := ensureSessionSetting(destinationWorktree); err != nil {
		return err
	}
	return nil
}

func legacySessionDirectory(worktree string) string {
	replacer := strings.NewReplacer("/", "-", ":", "-", "\\", "-")
	return "--" + replacer.Replace(strings.TrimPrefix(worktree, "/")) + "--"
}

func mergeSessionStore(sourceStaging, sourceDirectory, staging string, origins map[string][]string) error {
	return filepath.WalkDir(sourceStaging, func(current string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(sourceStaging, current)
		if err != nil {
			return err
		}
		if rel == "." {
			return nil
		}
		target := filepath.Join(staging, rel)
		if entry.IsDir() {
			if info, err := os.Lstat(target); err == nil && !info.IsDir() {
				return fmt.Errorf("divergent session directory %s", rel)
			} else if err != nil && !os.IsNotExist(err) {
				return err
			}
			return os.MkdirAll(target, 0o755)
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("unsupported session entry %s", current)
		}
		if _, err := os.Lstat(target); os.IsNotExist(err) {
			if err := copyRegularFile(current, target, info); err != nil {
				return err
			}
			origins[rel] = []string{sourceDirectory}
			return nil
		} else if err != nil {
			return err
		}
		currentData, err := os.ReadFile(current)
		if err != nil {
			return err
		}
		targetData, err := os.ReadFile(target)
		if err != nil {
			return err
		}
		if !bytes.Equal(currentData, targetData) {
			previous := "staged sessions"
			if len(origins[rel]) > 0 {
				previous = filepath.Join(origins[rel][0], rel)
			}
			return fmt.Errorf("divergent session file %s in %s and %s", rel, previous, filepath.Join(sourceDirectory, rel))
		}
		origins[rel] = append(origins[rel], sourceDirectory)
		return nil
	})
}

func copyRemoteTree(r remote, source, destination string) error {
	args := []string{"-a", "--protect-args"}
	if !r.local() {
		args = append(args, "-e", "ssh")
	}
	args = append(args, r.rsyncSource(source), destination+string(filepath.Separator))
	cmd := exec.Command("rsync", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return commandError(cmd, stderr.Bytes(), err)
	}
	return nil
}

func rehomeSessions(staging, destinationDirectory, destinationWorktree string, origins map[string][]string) error {
	links := map[string]string{}
	linksByName := map[string]string{}
	var files []string
	err := filepath.WalkDir(staging, func(current string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(staging, current)
		if err != nil {
			return err
		}
		files = append(files, current)
		if strings.HasSuffix(current, ".jsonl") {
			destinationPath := filepath.Join(destinationDirectory, rel)
			for _, sourceDirectory := range origins[rel] {
				sourcePath := filepath.Join(sourceDirectory, rel)
				links[sourcePath] = destinationPath
				if _, exists := linksByName[filepath.Base(sourcePath)]; !exists {
					linksByName[filepath.Base(sourcePath)] = destinationPath
				}
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, current := range files {
		rel, err := filepath.Rel(staging, current)
		if err != nil {
			return err
		}
		target := filepath.Join(destinationDirectory, rel)
		info, err := os.Stat(current)
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("unsupported session entry %s", current)
		}
		if !strings.HasSuffix(current, ".jsonl") {
			if err := copyRegularFile(current, target, info); err != nil {
				return err
			}
			continue
		}
		if len(origins[rel]) == 0 {
			return fmt.Errorf("session file %s has no source directory", rel)
		}
		if err := rehomeSession(current, target, origins[rel][0], destinationWorktree, links, linksByName, info); err != nil {
			return err
		}
	}
	return nil
}

func rehomeSession(source, destination, sourceDirectory, destinationWorktree string, links, linksByName map[string]string, info fs.FileInfo) error {
	data, err := os.ReadFile(source)
	if err != nil {
		return err
	}
	header, rest, _ := bytes.Cut(data, []byte("\n"))
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(header, &fields); err != nil {
		return fmt.Errorf("read session header %s: %w", source, err)
	}
	cwd, err := json.Marshal(destinationWorktree)
	if err != nil {
		return err
	}
	fields["cwd"] = cwd
	if rawParent, ok := fields["parentSession"]; ok {
		var parent string
		if err := json.Unmarshal(rawParent, &parent); err == nil && parent != "" {
			parentPath := parent
			if !filepath.IsAbs(parentPath) {
				parentPath = filepath.Join(sourceDirectory, parentPath)
			}
			parentPath = filepath.Clean(parentPath)
			mapped, ok := links[parentPath]
			if !ok {
				mapped, ok = linksByName[filepath.Base(parentPath)]
			}
			if ok {
				encoded, err := json.Marshal(mapped)
				if err != nil {
					return err
				}
				fields["parentSession"] = encoded
			}
		}
	}
	newHeader, err := json.Marshal(fields)
	if err != nil {
		return err
	}
	var output bytes.Buffer
	output.Write(newHeader)
	if len(rest) > 0 {
		output.WriteByte('\n')
		output.Write(rest)
	} else if len(data) > 0 && data[len(data)-1] == '\n' {
		output.WriteByte('\n')
	}
	if err := os.MkdirAll(filepath.Dir(destination), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(destination, output.Bytes(), info.Mode().Perm()); err != nil {
		return err
	}
	return os.Chtimes(destination, info.ModTime(), info.ModTime())
}

func ensureSessionSetting(worktree string) error {
	directory := filepath.Join(worktree, ".pi")
	filename := filepath.Join(directory, "settings.json")
	fields := map[string]json.RawMessage{}
	data, err := os.ReadFile(filename)
	if err == nil && len(bytes.TrimSpace(data)) > 0 {
		if err := json.Unmarshal(data, &fields); err != nil {
			return fmt.Errorf("read %s: %w", filename, err)
		}
	} else if err != nil && !os.IsNotExist(err) {
		return err
	}
	value, _ := json.Marshal(".pi/sessions")
	fields["sessionDir"] = value
	data, err = json.MarshalIndent(fields, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return err
	}
	temporary, err := os.CreateTemp(directory, ".settings-")
	if err != nil {
		return err
	}
	name := temporary.Name()
	defer os.Remove(name)
	if _, err := temporary.Write(data); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Chmod(0o644); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	return os.Rename(name, filename)
}
