// Command droplet-iphone is the Windows app's iPhone link transport (docs/iphone.md §1):
// the Android app's Go transport (android/iphonelink, with Pion), the same ICE-lite peer
// on UDP 1739 with the mesh certificate, run as a small helper process that the app
// (Droplet.Core/Iphone/IphoneTransport.cs) starts and talks to over its stdin and stdout.
//
// A separate process rather than a library loaded into .NET: Go's runtime and .NET's both
// handle the process's signals and exceptions, and don't share them well.
//
// Every message either way is one frame: a 4-byte big-endian length (of what follows), a
// kind byte, an 8-byte big-endian connection id, then the data.
//
//	app → helper   1 start (data: u16 port, u16 tries, u32 cert length, cert DER, PKCS#8 key; conn 0)
//	               2 text, 3 binary (one frame for the browser), 4 close
//	helper → app   1 listening (data: u16 port), 0 log (UTF-8), 5 failed (UTF-8: why)
//	               2 opened (data: JSON {"address","fp"}), 3 text, 4 binary, 6 closed
//
// It exits when its stdin closes (the app quit), so it never outlives the app.
//
//	CGO_ENABLED=0 GOOS=windows go build -trimpath -ldflags="-s -w -checklinkname=0" -o droplet-iphone.exe .
package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"os"
	"sync"
	"time"

	"dev.droplet/iphonelink"
)

const (
	inStart  = 1
	inText   = 2
	inBinary = 3
	inClose  = 4

	outLog       = 0
	outListening = 1
	outOpened    = 2
	outText      = 3
	outBinary    = 4
	outFailed    = 5
	outClosed    = 6

	maxFrame  = 256*1024 + 64
	highWater = 1024 * 1024 // a connection's buffer is kept under this, as the web app does
)

var (
	outMu sync.Mutex
	out   = bufio.NewWriterSize(os.Stdout, 64*1024)

	mu     sync.Mutex
	conns  = map[uint64]*iphonelink.Conn{}
	nextID uint64
)

func emit(kind byte, conn uint64, data []byte) {
	var h [13]byte
	binary.BigEndian.PutUint32(h[0:4], uint32(9+len(data)))
	h[4] = kind
	binary.BigEndian.PutUint64(h[5:13], conn)
	outMu.Lock()
	defer outMu.Unlock()
	_, _ = out.Write(h[:])
	_, _ = out.Write(data)
	_ = out.Flush()
}

type signer struct{ key *ecdsa.PrivateKey }

func (s signer) SignDigest(d []byte) ([]byte, error) { return ecdsa.SignASN1(rand.Reader, s.key, d) }

type receiver struct{ id uint64 }

func (r receiver) OnText(t string)   { emit(outText, r.id, []byte(t)) }
func (r receiver) OnBinary(b []byte) { emit(outBinary, r.id, b) }
func (r receiver) OnClose() {
	mu.Lock()
	delete(conns, r.id)
	mu.Unlock()
	emit(outClosed, r.id, nil)
}

type callbacks struct{}

func (callbacks) Opened(c *iphonelink.Conn) iphonelink.Receiver {
	mu.Lock()
	nextID++
	id := nextID
	conns[id] = c
	mu.Unlock()
	info, _ := json.Marshal(map[string]string{"address": c.Address(), "fp": c.RemoteFingerprint()})
	emit(outOpened, id, info)
	return receiver{id}
}

func (callbacks) Log(m string) { emit(outLog, 0, []byte(m)) }

func start(data []byte) (*iphonelink.Server, error) {
	if len(data) < 8 {
		return nil, errors.New("a malformed start")
	}
	port := int(binary.BigEndian.Uint16(data[0:2]))
	tries := int(binary.BigEndian.Uint16(data[2:4]))
	n := int(binary.BigEndian.Uint32(data[4:8]))
	if 8+n > len(data) {
		return nil, errors.New("a malformed start")
	}
	cert, rawKey := data[8:8+n], data[8+n:]
	k, err := x509.ParsePKCS8PrivateKey(rawKey)
	if err != nil {
		return nil, err
	}
	key, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("the mesh key isn't EC")
	}
	return iphonelink.Listen(port, tries, cert, signer{key}, callbacks{})
}

func conn(id uint64) *iphonelink.Conn {
	mu.Lock()
	defer mu.Unlock()
	return conns[id]
}

func main() {
	in := bufio.NewReaderSize(os.Stdin, 64*1024)
	var server *iphonelink.Server
	var h [13]byte
	for {
		if _, err := io.ReadFull(in, h[:]); err != nil {
			break // the app quit
		}
		n := int(binary.BigEndian.Uint32(h[0:4]))
		if n < 9 || n-9 > maxFrame {
			break
		}
		data := make([]byte, n-9)
		if _, err := io.ReadFull(in, data); err != nil {
			break
		}
		id := binary.BigEndian.Uint64(h[5:13])
		switch h[4] {
		case inStart:
			if server != nil {
				continue
			}
			s, err := start(data)
			if err != nil {
				emit(outFailed, 0, []byte(err.Error()))
				continue
			}
			server = s
			var p [2]byte
			binary.BigEndian.PutUint16(p[:], uint16(s.Port()))
			emit(outListening, 0, p[:])
		case inText, inBinary:
			c := conn(id)
			if c == nil {
				continue
			}
			// the browser's buffer stays under the high-water mark: this waits (and so does
			// the app, behind the pipe) while it drains
			for i := 0; c.Buffered() > highWater && i < 6000; i++ {
				time.Sleep(5 * time.Millisecond)
			}
			var err error
			if h[4] == inText {
				err = c.SendText(string(data))
			} else {
				err = c.SendBinary(data)
			}
			if err != nil {
				c.Close()
			}
		case inClose:
			if c := conn(id); c != nil {
				c.Close()
			}
		}
	}
	if server != nil {
		server.Close()
	}
	os.Exit(0)
}
