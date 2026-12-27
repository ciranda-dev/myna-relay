// SPDX-License-Identifier: AGPL-3.0-only

// Command entrypoint starts the relay in the Docker image: it writes the device keys of MYNA_RELAY_ALLOW to the
// allow file, runs kolo-node relay, passes its log through and prints the line to paste in Myna.
package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	dataDir  = "/data"
	koloNode = "/usr/local/bin/kolo-node"
	noHost   = "YOUR-SERVER-ADDRESS"
)

var (
	keyRe      = regexp.MustCompile(`^[0-9a-f]{64}$`)
	identityRe = regexp.MustCompile(`msg=identity key=([0-9a-f]{64})`)
	hostRe     = regexp.MustCompile(`^[A-Za-z0-9.-]+$`)
)

func main() {
	os.Exit(run())
}

func run() int {
	keys, err := parseKeys(os.Getenv("MYNA_RELAY_ALLOW"))
	if err == nil && len(keys) == 0 {
		err = errors.New("MYNA_RELAY_ALLOW is empty: put your devices' keys in it (\"myna relay show\" lists them, \"myna-app.myna relay show\" from the snap); the relay lets only your own devices in")
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "myna-relay:", err)
		return 2
	}
	port, err := parsePort(os.Getenv("MYNA_RELAY_PORT"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "myna-relay:", err)
		return 2
	}
	if h := os.Getenv("MYNA_RELAY_HOST"); h != "" && !hostRe.MatchString(h) {
		fmt.Fprintf(os.Stderr, "myna-relay: MYNA_RELAY_HOST must be an IPv4 address or a DNS name, not %q\n", h)
		return 2
	}
	allow := dataDir + "/allow.txt"
	if err := os.WriteFile(allow, []byte(strings.Join(keys, "\n")+"\n"), 0o600); err != nil {
		fmt.Fprintf(os.Stderr, "myna-relay: %v; %s must be a volume the image's user (65532) can write, as in docker-compose.yml\n", err, dataDir)
		return 1
	}

	cmd := exec.Command(koloNode, "relay",
		"-listen", "0.0.0.0:"+strconv.Itoa(port),
		"-identity", dataDir+"/relay.key",
		"-allow-file", allow,
		// The same limits as install.sh: a server with 1 GB of memory and up to 6 devices.
		"-relay-max-conns", "16",
		"-relay-max-conns-per-ip", "8",
		"-relay-max-sessions", "4",
		"-relay-stream-window", "65536",
		"-relay-conn-window", "65536",
	)
	cmd.Stdout = os.Stdout
	logs, err := cmd.StderrPipe()
	if err != nil {
		fmt.Fprintln(os.Stderr, "myna-relay:", err)
		return 1
	}
	hostc := make(chan string, 1)
	go func() { hostc <- host() }()
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT)
	if err := cmd.Start(); err != nil {
		fmt.Fprintln(os.Stderr, "myna-relay:", err)
		return 1
	}
	go func() {
		for s := range sigs {
			cmd.Process.Signal(s)
		}
	}()

	passLog(logs, os.Stderr, func(key string) {
		go func() { fmt.Print(pasteText(<-hostc, port, key, len(keys))) }()
	})
	err = cmd.Wait()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		if ws, ok := exit.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
			fmt.Fprintln(os.Stderr, "myna-relay: the relay was stopped by", ws.Signal())
			return 128 + int(ws.Signal())
		}
		return exit.ExitCode()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "myna-relay:", err)
		return 1
	}
	return 0
}

// parseKeys reads device keys separated by spaces, commas or new lines.
func parseKeys(s string) ([]string, error) {
	var keys []string
	seen := map[string]bool{}
	for _, k := range strings.FieldsFunc(s, func(r rune) bool { return r == ',' || r == ' ' || r == '\n' || r == '\t' || r == '\r' }) {
		k = strings.ToLower(k)
		if !keyRe.MatchString(k) {
			return nil, fmt.Errorf("not a device key (64 hex characters) in MYNA_RELAY_ALLOW: %q", k)
		}
		if !seen[k] {
			seen[k] = true
			keys = append(keys, k)
		}
	}
	return keys, nil
}

func parsePort(s string) (int, error) {
	if s == "" {
		return 443, nil
	}
	p, err := strconv.Atoi(s)
	if err != nil || p < 1 || p > 65535 {
		return 0, fmt.Errorf("MYNA_RELAY_PORT must be a port number, not %q", s)
	}
	return p, nil
}

// passLog copies the relay's log to w until it ends and calls found with the relay key it logs at start.
func passLog(r io.Reader, w io.Writer, found func(key string)) {
	br := bufio.NewReader(r)
	for {
		line, err := br.ReadString('\n')
		io.WriteString(w, line)
		if m := identityRe.FindStringSubmatch(line); m != nil {
			found(m[1])
		}
		if err != nil {
			return
		}
	}
}

// host returns MYNA_RELAY_HOST, checked by run, or else the public IPv4 address Amazon's checkip service sees,
// since a container does not know the address of its server.
func host() string {
	if h := os.Getenv("MYNA_RELAY_HOST"); h != "" {
		return h
	}
	ip, err := publicIP()
	if err != nil {
		fmt.Fprintf(os.Stderr, "myna-relay: could not find this server's public IPv4 address (%v); set MYNA_RELAY_HOST in .env\n", err)
		return noHost
	}
	return ip
}

func publicIP() (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://checkip.amazonaws.com", nil)
	if err != nil {
		return "", err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 64))
	if err != nil {
		return "", err
	}
	a, err := netip.ParseAddr(strings.TrimSpace(string(b)))
	if err != nil || !a.Is4() {
		return "", fmt.Errorf("checkip answered %q", b)
	}
	return a.String(), nil
}

func pasteText(host string, port int, key string, devices int) string {
	note := ""
	if host == noHost {
		note = "Replace " + noHost + " with your server's public IPv4 address or DNS name.\n"
	}
	return fmt.Sprintf(`
Your relay is running for %d device(s). In Myna, open Settings > Devices > Add your relay, and paste:

    %s:%d@%s

%sDo it on each device that cannot connect directly. If your provider has its own firewall
(a "security group" or "firewall" page), allow UDP port %d there too.

`, devices, host, port, key, note, port)
}
