package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
	"strings"
	"time"
)

// Packet types of the Source RCON protocol, which Minecraft speaks.
const (
	typeResponse int32 = 0
	typeCommand  int32 = 2
	typeAuth     int32 = 3
	// typeMarker is a type Minecraft does not know. It answers one with
	// "Unknown request 64" under the same id, after everything it sent
	// before, which is how Run knows a long reply has ended.
	typeMarker int32 = 0x64
)

// The largest packet Minecraft sends is 4096 bytes of body plus framing; a
// length past this means the stream is not RCON.
const maxPacket = 4096 + 14

// ErrAuth is a wrong RCON password.
var ErrAuth = errors.New("rcon: wrong password")

// rconConn is one authenticated RCON connection.
type rconConn struct {
	conn net.Conn
	id   int32
}

// dialRCON connects to addr and logs in with password.
func dialRCON(addr, password string, timeout time.Duration) (*rconConn, error) {
	conn, err := net.DialTimeout("tcp", addr, timeout)
	if err != nil {
		return nil, err
	}
	c := &rconConn{conn: conn}
	if err := c.auth(password); err != nil {
		conn.Close()
		return nil, err
	}
	return c, nil
}

func (c *rconConn) Close() error { return c.conn.Close() }

func (c *rconConn) auth(password string) error {
	id, err := c.send(typeAuth, password)
	if err != nil {
		return err
	}
	// Minecraft answers a login with one packet whose id is -1 on failure.
	gotID, _, err := c.read()
	if err != nil {
		return err
	}
	if gotID == -1 || gotID != id {
		return ErrAuth
	}
	return nil
}

// Run sends one command and returns the server's whole reply.
//
// Minecraft splits a reply over 4096 bytes into several packets with no
// end marker of its own (a modded /help is far past that), so Run sends a
// marker packet and reads until its answer arrives. The marker goes only
// after the first reply packet: Minecraft takes each socket read as exactly
// one packet and hangs up if two arrive together, and by then it has read
// the command and written its whole reply.
func (c *rconConn) Run(command string) (string, error) {
	cmdID, err := c.send(typeCommand, command)
	if err != nil {
		return "", err
	}
	var markerID int32 // ids start at 1, so 0 is "not sent yet"
	var reply strings.Builder
	for {
		id, body, err := c.read()
		if err != nil {
			return reply.String(), err
		}
		switch id {
		case cmdID:
			reply.WriteString(body)
			if markerID == 0 {
				if markerID, err = c.send(typeMarker, ""); err != nil {
					return reply.String(), err
				}
			}
		case markerID:
			return stripFormatting(reply.String()), nil
		}
	}
}

// formatting is Minecraft's § colour and style codes, which some servers and
// mods leave in RCON replies.
var formatting = regexp.MustCompile("§[0-9a-fk-orA-FK-OR]")

func stripFormatting(s string) string { return formatting.ReplaceAllString(s, "") }

func (c *rconConn) send(typ int32, body string) (int32, error) {
	c.id++
	var buf bytes.Buffer
	// length counts id, type, body and the two NUL terminators.
	binary.Write(&buf, binary.LittleEndian, int32(4+4+len(body)+2))
	binary.Write(&buf, binary.LittleEndian, c.id)
	binary.Write(&buf, binary.LittleEndian, typ)
	buf.WriteString(body)
	buf.Write([]byte{0, 0})
	c.conn.SetDeadline(time.Now().Add(30 * time.Second))
	_, err := c.conn.Write(buf.Bytes())
	return c.id, err
}

func (c *rconConn) read() (id int32, body string, err error) {
	var length int32
	if err := binary.Read(c.conn, binary.LittleEndian, &length); err != nil {
		return 0, "", err
	}
	if length < 10 || length > maxPacket {
		return 0, "", fmt.Errorf("rcon: bad packet length %d", length)
	}
	p := make([]byte, length)
	if _, err := io.ReadFull(c.conn, p); err != nil {
		return 0, "", err
	}
	id = int32(binary.LittleEndian.Uint32(p[0:4]))
	return id, string(bytes.TrimRight(p[8:], "\x00")), nil
}
