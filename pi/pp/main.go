package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"unicode"
)

const usage = "usage: pp SOURCE [DESTINATION]\n"

type source struct {
	User   string
	Host   string
	Path   string
	Branch string
	raw    string
}

func parseSource(value string) (source, error) {
	var s source
	branchSeparator := strings.LastIndex(value, ":")
	if branchSeparator <= 0 || branchSeparator == len(value)-1 {
		return s, fmt.Errorf("SOURCE must be [USER@]HOST:REMOTE_PATH:BRANCH")
	}
	pathSeparator := strings.Index(value[:branchSeparator], ":")
	if pathSeparator <= 0 {
		return s, fmt.Errorf("SOURCE must be [USER@]HOST:REMOTE_PATH:BRANCH")
	}
	address := value[:pathSeparator]
	at := strings.LastIndex(address, "@")
	if at == 0 || at == len(address)-1 {
		return s, fmt.Errorf("SOURCE has an invalid user or host")
	}
	if at > 0 {
		s.User = address[:at]
		address = address[at+1:]
	}
	s.Host = address
	s.Path = value[pathSeparator+1 : branchSeparator]
	s.Branch = value[branchSeparator+1:]
	s.raw = value
	if s.Host == "" || s.Path == "" || s.Branch == "" || hasControl(value) {
		return s, fmt.Errorf("SOURCE must be [USER@]HOST:REMOTE_PATH:BRANCH")
	}
	return s, nil
}

type destination struct {
	Path string
	Name string
}

func defaultName(s source) string {
	return normalizeName(s.Host) + "/" + s.Branch
}

func worktreeName(branch string) string {
	return normalizeName(branch)
}

func normalizeName(value string) string {
	var b strings.Builder
	separator := false
	for _, r := range value {
		valid := unicode.IsLetter(r) || unicode.IsDigit(r) || r == '.' || r == '_' || r == '-'
		if valid {
			if separator && b.Len() > 0 {
				b.WriteByte('-')
			}
			separator = false
			b.WriteRune(r)
		} else {
			separator = true
		}
	}
	name := b.String()
	for strings.Contains(name, "..") {
		name = strings.ReplaceAll(name, "..", "-")
	}
	for strings.Contains(name, "--") || strings.Contains(name, "-.") || strings.Contains(name, ".-") {
		name = strings.NewReplacer("--", "-", "-.", "-", ".-", "-").Replace(name)
	}
	name = strings.Trim(name, ".-")
	name = strings.ReplaceAll(name, "@{", "-")
	if strings.HasSuffix(name, ".lock") {
		name = strings.TrimSuffix(name, ".lock") + "-lock"
	}
	if name == "" || name == "@" {
		return "handoff"
	}
	return name
}

func validName(name string) bool {
	if name == "" || name == "@" || strings.HasPrefix(name, "-") || strings.HasPrefix(name, "/") || strings.HasSuffix(name, "/") || strings.HasSuffix(name, ".") {
		return false
	}
	if strings.Contains(name, "//") || strings.Contains(name, "..") || strings.Contains(name, "@{") || strings.ContainsAny(name, "\\~^:?*[ ") || hasControl(name) {
		return false
	}
	for _, component := range strings.Split(name, "/") {
		if strings.HasPrefix(component, ".") || strings.HasSuffix(component, ".lock") {
			return false
		}
	}
	return true
}

func resolveDestination(s source, value *string, remoteHome, localHome string) (destination, error) {
	var localPath, name string
	if value != nil {
		separator := strings.LastIndex(*value, ":")
		switch {
		case separator < 0:
			localPath = *value
		case separator == 0:
			name = (*value)[1:]
		default:
			localPath = (*value)[:separator]
			name = (*value)[separator+1:]
		}
		if localPath == "" && name == "" {
			return destination{}, fmt.Errorf("DESTINATION must be LOCAL_PATH[:NAME] or :NAME")
		}
	}
	if name == "" {
		name = defaultName(s)
	} else if !validName(name) {
		return destination{}, fmt.Errorf("invalid destination name %q", name)
	}
	if localPath == "" {
		remotePath := expandRemotePath(s.Path, remoteHome)
		rel, err := filepath.Rel(remoteHome, remotePath)
		if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			return destination{}, fmt.Errorf("cannot mirror %s beneath the local home; pass LOCAL_PATH", remotePath)
		}
		localPath = filepath.Join(localHome, rel)
	} else {
		var err error
		localPath, err = expandLocalPath(localPath, localHome)
		if err != nil {
			return destination{}, err
		}
	}
	return destination{Path: filepath.Clean(localPath), Name: name}, nil
}

func expandLocalPath(value, home string) (string, error) {
	if value == "~" {
		return home, nil
	}
	if strings.HasPrefix(value, "~/") {
		value = filepath.Join(home, value[2:])
	}
	return filepath.Abs(value)
}

func hasControl(value string) bool {
	return strings.ContainsFunc(value, func(r rune) bool { return unicode.IsControl(r) })
}

func shellQuote(value string) string {
	return "'" + strings.ReplaceAll(value, "'", "'\\''") + "'"
}

func shellCommand(name string, args ...string) string {
	parts := []string{shellQuote(name)}
	for _, arg := range args {
		parts = append(parts, shellQuote(arg))
	}
	return strings.Join(parts, " ")
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) > 0 && args[0] == "__complete" {
		if err := complete(args[1:], stdout); err != nil {
			fmt.Fprintf(stderr, "pp: %v\n", err)
			return 1
		}
		return 0
	}
	if len(args) < 1 || len(args) > 2 || strings.HasPrefix(args[0], "-") || (len(args) == 2 && strings.HasPrefix(args[1], "-")) {
		fmt.Fprint(stderr, usage)
		return 2
	}
	worktree, err := handoff(args, stderr)
	if err != nil {
		fmt.Fprintf(stderr, "pp: %v\n", err)
		return 1
	}
	fmt.Fprintf(stdout, "cd %s && pi --continue\n", shellQuote(worktree))
	return 0
}

func explicitDestinationCommand(s source, d destination) string {
	return "pp " + shellQuote(s.raw) + " " + shellQuote(d.Path+":"+d.Name)
}

func complete(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return fmt.Errorf("incomplete completion helper")
	}
	switch args[0] {
	case "hosts":
		if len(args) != 1 {
			return fmt.Errorf("usage: pp __complete hosts")
		}
		hosts, err := knownHosts()
		if err != nil {
			return err
		}
		for _, host := range hosts {
			fmt.Fprintln(stdout, host)
		}
		return nil
	case "remote-dirs":
		if len(args) != 4 {
			return fmt.Errorf("usage: pp __complete remote-dirs USER HOST PATH_PREFIX")
		}
		dirs, err := completeRemoteDirs(args[1], args[2], args[3])
		if err != nil {
			return err
		}
		for _, dir := range dirs {
			fmt.Fprintln(stdout, dir)
		}
		return nil
	case "branches":
		if len(args) != 4 {
			return fmt.Errorf("usage: pp __complete branches USER HOST REPOSITORY")
		}
		r := remote{User: args[1], Host: args[2], completion: true}
		home, err := r.home()
		if err != nil {
			return err
		}
		out, err := r.output("git", "-C", expandRemotePath(args[3], home), "for-each-ref", "--format=%(refname:short)", "refs/heads")
		if err != nil {
			return err
		}
		_, err = stdout.Write(out)
		return err
	case "destination-names":
		if len(args) != 3 {
			return fmt.Errorf("usage: pp __complete destination-names SOURCE LOCAL_PATH")
		}
		s, err := parseSource(args[1])
		if err != nil {
			return err
		}
		localPath := args[2]
		if localPath == "" {
			r := remote{User: s.User, Host: s.Host, completion: true}
			remoteHome, err := r.home()
			if err != nil {
				return err
			}
			localHome, err := os.UserHomeDir()
			if err != nil {
				return err
			}
			d, err := resolveDestination(s, nil, remoteHome, localHome)
			if err != nil {
				return err
			}
			localPath = d.Path
		} else {
			home, err := os.UserHomeDir()
			if err != nil {
				return err
			}
			localPath, err = expandLocalPath(localPath, home)
			if err != nil {
				return err
			}
		}
		name := firstAvailableName(localPath, defaultName(s))
		fmt.Fprintln(stdout, name)
		return nil
	default:
		return fmt.Errorf("unknown completion helper %q", args[0])
	}
}

func knownHosts() ([]string, error) {
	set := map[string]bool{"local": true}
	for _, host := range rexHosts() {
		set[host] = true
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return nil, err
	}
	for _, filename := range []string{filepath.Join(home, ".ssh", "config"), "/etc/ssh/ssh_config"} {
		data, err := os.ReadFile(filename)
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(data), "\n") {
			fields := strings.Fields(line)
			if len(fields) < 2 || !strings.EqualFold(fields[0], "Host") {
				continue
			}
			for _, host := range fields[1:] {
				if !strings.ContainsAny(host, "*?!") {
					set[host] = true
				}
			}
		}
	}
	hosts := make([]string, 0, len(set))
	for host := range set {
		hosts = append(hosts, host)
	}
	sort.Strings(hosts)
	return hosts, nil
}

func rexHosts() []string {
	cmd := exec.Command("rex", "--autostart=false", "--timeout", "10s", "hosts", "list", "--json")
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	var listing struct {
		Hosts []struct {
			Host struct {
				Label string `json:"label"`
			} `json:"host"`
		} `json:"hosts"`
	}
	if err := json.Unmarshal(out, &listing); err != nil {
		return nil
	}
	hosts := make([]string, 0, len(listing.Hosts))
	for _, entry := range listing.Hosts {
		if entry.Host.Label != "" {
			hosts = append(hosts, entry.Host.Label)
		}
	}
	return hosts
}
