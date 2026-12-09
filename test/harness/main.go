// SPDX-License-Identifier: AGPL-3.0-only

// Command harness checks a Myna relay from outside: two kolo-swarm nodes that cannot reach each other directly must
// connect through it, and a key that is not on its allow list must be refused.
//
//	harness keys DIR                 make a.key, b.key and c.key in DIR and print their public keys
//	harness connect LINE DIR         a and b (both allowed) connect through the relay and echo a message
//	harness reserve LINE KEYFILE     exit 0 if the relay lets this key reserve, 3 if it refuses it
//	harness hold-udp PORT            keep a UDP port busy until killed
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"time"

	kolodht "github.com/ciranda-dev/kolo-dht"
	koloid "github.com/ciranda-dev/kolo-id"
	kolorelay "github.com/ciranda-dev/kolo-relay"
	kolosecure "github.com/ciranda-dev/kolo-secure"
	koloswarm "github.com/ciranda-dev/kolo-swarm"
	kolotransport "github.com/ciranda-dev/kolo-transport"
)

func main() {
	log.SetFlags(0)
	log.SetPrefix("harness: ")
	if len(os.Args) < 3 {
		log.Fatal("usage: harness keys DIR | connect LINE DIR | reserve LINE KEYFILE | hold-udp PORT")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	switch os.Args[1] {
	case "keys":
		keys(os.Args[2])
	case "connect":
		need(4)
		connect(ctx, relay(os.Args[2]), os.Args[3])
	case "reserve":
		need(4)
		os.Exit(reserve(ctx, relay(os.Args[2]), load(os.Args[3])))
	case "hold-udp":
		pc, err := net.ListenPacket("udp4", "0.0.0.0:"+os.Args[2])
		if err != nil {
			log.Fatal(err)
		}
		defer pc.Close()
		select {}
	default:
		log.Fatalf("unknown command %q", os.Args[1])
	}
}

func need(n int) {
	if len(os.Args) != n {
		log.Fatalf("%s takes %d arguments", os.Args[1], n-2)
	}
}

func relay(line string) koloswarm.Relay {
	rs, err := koloswarm.ParseRelays(line)
	if err != nil || len(rs) != 1 {
		log.Fatalf("relay line %q: %v", line, err)
	}
	return rs[0]
}

func load(path string) *koloid.Identity {
	id, err := koloid.Load(path)
	if err != nil {
		log.Fatal(err)
	}
	return id
}

func keys(dir string) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		log.Fatal(err)
	}
	for _, name := range []string{"a", "b", "c"} {
		path := filepath.Join(dir, name+".key")
		id, err := koloid.Load(path)
		if errors.Is(err, fs.ErrNotExist) {
			if id, err = koloid.Generate(); err != nil {
				log.Fatal(err)
			}
			if err := id.SaveNew(path); err != nil {
				log.Fatal(err)
			}
		} else if err != nil {
			log.Fatal(err)
		}
		fmt.Println(name, id.PublicKeyString())
	}
}

// localIP returns the address this host uses to reach the relay; nothing is sent.
func localIP(r koloswarm.Relay) netip.Addr {
	c, err := net.Dial("udp4", r.Addr)
	if err != nil {
		log.Fatal(err)
	}
	defer c.Close()
	return c.LocalAddr().(*net.UDPAddr).AddrPort().Addr()
}

func connect(ctx context.Context, r koloswarm.Relay, dir string) {
	ip := localIP(r)
	sid, err := koloid.Generate()
	if err != nil {
		log.Fatal(err)
	}
	server, err := kolodht.New(ctx, netip.AddrPortFrom(ip, 0).String(), sid, &kolodht.Config{Server: true})
	if err != nil {
		log.Fatal(err)
	}
	defer server.Close()
	saddr := server.Addr().(*net.UDPAddr).AddrPort()

	// Each node accepts connections from the entry node only, like a device behind a network that lets nothing in.
	onlyServer := func(a netip.AddrPort) bool { return a.Addr().Unmap() == saddr.Addr() && a.Port() == saddr.Port() }
	node := func(name string) *koloswarm.Swarm {
		cfg := &koloswarm.Config{
			Relays: []koloswarm.Relay{r},
			DHT: &kolodht.Config{PunchTimeout: 3 * time.Second,
				Secure: &kolosecure.Config{Transport: &kolotransport.Config{AcceptFunc: onlyServer}}},
		}
		s, err := koloswarm.New(ctx, netip.AddrPortFrom(ip, 0).String(), load(filepath.Join(dir, name+".key")), cfg)
		if err != nil {
			log.Fatal(err)
		}
		if err := s.Bootstrap(ctx, []netip.AddrPort{saddr}); err != nil {
			log.Fatal(err)
		}
		return s
	}
	a, b := node("a"), node("b")
	defer a.Close()
	defer b.Close()

	topic := koloswarm.Topic(sha256.Sum256([]byte("myna-relay test")))
	if err := a.Join(ctx, topic, &koloswarm.JoinOptions{Announce: true}); err != nil {
		log.Fatal(err)
	}
	if err := b.Join(ctx, topic, &koloswarm.JoinOptions{Announce: true, Lookup: true}); err != nil {
		log.Fatal(err)
	}
	start := time.Now()
	pa, pb := connected(ctx, a, "a"), connected(ctx, b, "b")
	for _, p := range []*koloswarm.Peer{pa, pb} {
		rc, ok := p.Conn().(*kolorelay.Conn)
		if p.Direct() || !ok {
			log.Fatal("the nodes connected directly, not through the relay")
		}
		if !rc.RelayPublicKey().Equal(r.PublicKey) {
			log.Fatal("the nodes connected through another relay")
		}
	}
	go func() {
		st, err := pa.Conn().AcceptStream(ctx)
		if err != nil {
			log.Printf("a: accept stream: %v", err)
			return
		}
		if _, err := io.Copy(st, st); err != nil {
			log.Printf("a: echo: %v", err)
		}
		st.Close()
	}()
	st, err := pb.Conn().OpenStream(ctx)
	if err != nil {
		log.Fatal(err)
	}
	msg := []byte("hello through the relay")
	if _, err := st.Write(msg); err != nil {
		log.Fatal(err)
	}
	st.Close()
	reply, err := io.ReadAll(st)
	if err != nil || string(reply) != string(msg) {
		log.Fatalf("echo: %q, %v", reply, err)
	}
	fmt.Printf("ok: a and b connected through relay %s in %v and echoed %q\n",
		hex.EncodeToString(r.PublicKey)[:16], time.Since(start).Round(time.Second), reply)

	// c is not on the allow list: the relay must not let it reach a, which holds a reservation there. b, which is
	// on the list, dials the same way first, so c's failure comes from the list and not from a missing reservation.
	bc, err := kolorelay.Dial(ctx, r.Addr, r.PublicKey, load(filepath.Join(dir, "b.key")), a.PublicKey(), nil)
	if err != nil {
		log.Fatalf("b could not dial a through the relay: %v", err)
	}
	bc.Close()
	c, err := kolorelay.Dial(ctx, r.Addr, r.PublicKey, load(filepath.Join(dir, "c.key")), a.PublicKey(), nil)
	if err == nil {
		c.Close()
		log.Fatal("c, which is not on the allow list, reached a through the relay")
	}
	if !errors.Is(err, kolorelay.ErrUnavailable) && !errors.Is(err, kolorelay.ErrNotAllowed) {
		log.Fatalf("c's dial failed for another reason: %v", err)
	}
	fmt.Println("ok: c, not on the allow list, cannot reach a:", err)
}

// connected waits for s's first Connected event, logging what comes before it.
func connected(ctx context.Context, s *koloswarm.Swarm, name string) *koloswarm.Peer {
	for {
		ev, err := s.Next(ctx)
		if err != nil {
			log.Fatalf("%s: %v", name, err)
		}
		switch ev.Kind {
		case koloswarm.Connected:
			return ev.Peer
		case koloswarm.RelayChanged:
			if ev.Err != nil {
				log.Fatalf("%s: the relay refused its reservation: %v", name, ev.Err)
			}
		}
	}
}

func reserve(ctx context.Context, r koloswarm.Relay, id *koloid.Identity) int {
	res, err := kolorelay.Reserve(ctx, r.Addr, r.PublicKey, id, nil)
	switch {
	case err == nil:
		res.Close()
		fmt.Println("ok: reserved")
		return 0
	case errors.Is(err, kolorelay.ErrNotAllowed):
		fmt.Println("ok: refused:", err)
		return 3
	default:
		fmt.Println("error:", err)
		return 1
	}
}
