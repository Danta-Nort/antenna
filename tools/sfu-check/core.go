// SPDX-License-Identifier: AGPL-3.0-only

package main

// The control protocol to the core in this process (CONTROL, over the in-process connections of antenna-mobile): one
// connection holds the owner session (`login` with `hold`), one hears the events, and every request goes on a
// new connection per request (a control connection carries one request and its answer). Only what a group call member
// needs.

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

type coreAPI interface {
	open() (int64, <-chan []byte, error)
	write(conn int64, b []byte) error
	groupCallKey(group string, epoch uint64, index uint32, ctx uint64) ([]byte, error)
	stop()
}

// controlProto is the control protocol version the requests here are written for.
const controlProto = "x-control/9"

type coreConn struct {
	api   coreAPI
	id    int64
	lines chan map[string]any
}

func openConn(api coreAPI, session string) (*coreConn, error) {
	id, ch, err := api.open()
	if err != nil {
		return nil, err
	}
	c := &coreConn{api: api, id: id, lines: make(chan map[string]any, 256)}
	go func() {
		var buf bytes.Buffer
		for b := range ch {
			buf.Write(b)
			for {
				line, err := buf.ReadBytes('\n')
				if err != nil {
					// An incomplete line waits for its rest
					rest := append([]byte{}, line...)
					buf.Reset()
					buf.Write(rest)
					break
				}
				var m map[string]any
				if json.Unmarshal(line, &m) == nil {
					debugf("core %d < %.200s", id, line)
					c.lines <- m
				}
			}
		}
		debugf("core %d ended", id)
		close(c.lines)
	}()
	hello := map[string]any{"proto": controlProto, "role": "owner"}
	if session != "" {
		hello["session"] = session
	}
	if err := c.send(map[string]any{"hello": hello}); err != nil {
		return nil, err
	}
	m, err := c.next(10 * time.Second)
	if err != nil {
		return nil, err
	}
	if _, ok := m["hello_ok"]; !ok {
		return nil, fmt.Errorf("core: hello refused: %v", m)
	}
	return c, nil
}

func (c *coreConn) send(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	debugf("core %d > %.120s", c.id, b)
	return c.api.write(c.id, append(b, '\n'))
}

func (c *coreConn) next(timeout time.Duration) (map[string]any, error) {
	select {
	case m, ok := <-c.lines:
		if !ok {
			return nil, errors.New("core: the connection ended")
		}
		return m, nil
	case <-time.After(timeout):
		return nil, errors.New("core: no answer")
	}
}

// request sends one request and returns its final `ok` (events in between are skipped).
func (c *coreConn) request(req map[string]any) (map[string]any, error) {
	if err := c.send(map[string]any{"req": req}); err != nil {
		return nil, err
	}
	for {
		m, err := c.next(60 * time.Second)
		if err != nil {
			return nil, err
		}
		if ok, has := m["ok"]; has {
			o, _ := ok.(map[string]any)
			return o, nil
		}
		if e, has := m["err"]; has {
			return nil, fmt.Errorf("core: %v: %v", req["cmd"], e)
		}
	}
}

// coreClient is a member's control access to its core: requests, and the events of the subscription.
type coreClient struct {
	api     coreAPI
	held    *coreConn
	session string
	events  chan map[string]any
}

// unlockAndLogin unlocks the node with the owner's password and opens a held owner session.
func unlockAndLogin(api coreAPI, password string) (*coreClient, error) {
	unlock, err := openConn(api, "")
	if err != nil {
		return nil, err
	}
	if _, err := unlock.request(map[string]any{"cmd": "unlock", "password": password}); err != nil {
		return nil, err
	}
	// The node closes the connections it had before it unlocked (once its state has changed): the session goes on a
	// new one, opened after that
	for done := time.After(10 * time.Second); ; {
		select {
		case _, ok := <-unlock.lines:
			if ok {
				continue
			}
		case <-done:
		}
		break
	}
	first, err := openConn(api, "")
	if err != nil {
		return nil, err
	}
	if err := first.send(map[string]any{"req": map[string]any{"cmd": "login", "password": password, "hold": true}}); err != nil {
		return nil, err
	}
	var session string
	for session == "" {
		m, err := first.next(30 * time.Second)
		if err != nil {
			return nil, err
		}
		if ev, ok := m["event"].(map[string]any); ok && ev["kind"] == "session" {
			session, _ = ev["token"].(string)
		}
		if e, has := m["err"]; has {
			return nil, fmt.Errorf("core: login: %v", e)
		}
	}
	evc, err := openConn(api, session)
	if err != nil {
		return nil, err
	}
	if err := evc.send(map[string]any{"req": map[string]any{"cmd": "subscribe"}}); err != nil {
		return nil, err
	}
	cc := &coreClient{api: api, held: first, session: session, events: make(chan map[string]any, 256)}
	go func() {
		for m := range evc.lines {
			if ev, ok := m["event"].(map[string]any); ok {
				cc.events <- ev
			}
		}
	}()
	return cc, nil
}

// request opens a connection for one request, as every control client does (one request, one final answer).
func (cc *coreClient) request(req map[string]any) (map[string]any, error) {
	c, err := openConn(cc.api, cc.session)
	if err != nil {
		return nil, err
	}
	return c.request(req)
}
