// Command iphonelink is the Windows app's iPhone link transport (docs/iphone.md §1),
// built as a C library (droplet_iphone.dll; libdroplet_iphone.so on Linux, for the
// tests). It's the Android app's Go transport (android/iphonelink, with Pion), the
// same ICE-lite peer on UDP 1739 with the mesh certificate, behind a small C API
// that .NET calls with P/Invoke (Droplet.Core/Iphone/IphoneTransport.cs).
//
// The mesh key stays in .NET: Pion asks it to sign each DTLS handshake's digest
// through the sign callback. Everything else that happens (a browser's channel
// opened, a frame, a close, a log line) comes back through the event callback,
// on the transport's own threads, in order for each connection.
//
//	go build -buildmode=c-shared -trimpath -ldflags="-s -w -checklinkname=0" -o droplet_iphone.dll .
package main

/*
#include <stdint.h>

typedef void (*droplet_event)(int64_t conn, int32_t kind, const uint8_t* data, int32_t len);
typedef int32_t (*droplet_sign)(const uint8_t* digest, int32_t len, uint8_t* out, int32_t cap);

static void droplet_call_event(droplet_event f, int64_t conn, int32_t kind, const uint8_t* data, int32_t len) {
	f(conn, kind, data, len);
}

static int32_t droplet_call_sign(droplet_sign f, const uint8_t* digest, int32_t len, uint8_t* out, int32_t cap) {
	return f(digest, len, out, cap);
}
*/
import "C"

import (
	"encoding/json"
	"errors"
	"sync"
	"sync/atomic"
	"unsafe"

	"dev.droplet/iphonelink"
)

// What an event is (the event callback's kind).
const (
	eventLog    = 0 // data: the line, UTF-8
	eventOpened = 1 // data: {"address","fp"} (fp: SHA-256 of the browser's DTLS certificate, hex)
	eventText   = 2 // data: one text frame, UTF-8
	eventBinary = 3 // data: one binary frame
	eventClosed = 4 // no data
)

var (
	mu      sync.Mutex
	server  *iphonelink.Server
	onEvent C.droplet_event
	onSign  C.droplet_sign
	conns   = map[int64]*iphonelink.Conn{}
	nextID  atomic.Int64
)

func emit(conn int64, kind int, data []byte) {
	mu.Lock()
	f := onEvent
	mu.Unlock()
	if f == nil {
		return
	}
	var p *C.uint8_t
	if len(data) > 0 {
		p = (*C.uint8_t)(unsafe.Pointer(&data[0]))
	}
	C.droplet_call_event(f, C.int64_t(conn), C.int32_t(kind), p, C.int32_t(len(data)))
}

type signer struct{}

func (signer) SignDigest(digest []byte) ([]byte, error) {
	mu.Lock()
	f := onSign
	mu.Unlock()
	if f == nil || len(digest) == 0 {
		return nil, errors.New("no signer")
	}
	out := make([]byte, 160)
	n := C.droplet_call_sign(f, (*C.uint8_t)(unsafe.Pointer(&digest[0])), C.int32_t(len(digest)),
		(*C.uint8_t)(unsafe.Pointer(&out[0])), C.int32_t(len(out)))
	if n <= 0 || int(n) > len(out) {
		return nil, errors.New("the mesh key couldn't sign")
	}
	return out[:n], nil
}

type receiver struct{ id int64 }

func (r receiver) OnText(text string) { emit(r.id, eventText, []byte(text)) }
func (r receiver) OnBinary(b []byte)  { emit(r.id, eventBinary, b) }
func (r receiver) OnClose() {
	mu.Lock()
	delete(conns, r.id)
	mu.Unlock()
	emit(r.id, eventClosed, nil)
}

type callbacks struct{}

func (callbacks) Opened(c *iphonelink.Conn) iphonelink.Receiver {
	id := nextID.Add(1)
	mu.Lock()
	conns[id] = c
	mu.Unlock()
	info, _ := json.Marshal(map[string]string{"address": c.Address(), "fp": c.RemoteFingerprint()})
	emit(id, eventOpened, info)
	return receiver{id}
}

func (callbacks) Log(msg string) { emit(0, eventLog, []byte(msg)) }

func conn(id int64) *iphonelink.Conn {
	mu.Lock()
	defer mu.Unlock()
	return conns[int64(id)]
}

// DropletIphoneListen opens the first free UDP port of port..port+tries-1 for browsers,
// with the mesh certificate (DER). Returns the port, or 0 (the reason went to the log).
// One server at a time: a second call closes the first.
//
//export DropletIphoneListen
func DropletIphoneListen(port, tries C.int32_t, cert *C.uint8_t, certLen C.int32_t, event C.droplet_event, sign C.droplet_sign) C.int32_t {
	der := C.GoBytes(unsafe.Pointer(cert), certLen)
	DropletIphoneStop()
	mu.Lock()
	onEvent, onSign = event, sign
	mu.Unlock()
	s, err := iphonelink.Listen(int(port), int(tries), der, signer{}, callbacks{})
	if err != nil {
		emit(0, eventLog, []byte("iphone: can't listen: "+err.Error()))
		return 0
	}
	mu.Lock()
	server = s
	mu.Unlock()
	return C.int32_t(s.Port())
}

// DropletIphoneStop stops listening and drops every connection.
//
//export DropletIphoneStop
func DropletIphoneStop() {
	mu.Lock()
	s := server
	server = nil
	mu.Unlock()
	if s != nil {
		s.Close()
	}
}

// DropletIphoneSend sends one frame (text: UTF-8) on a connection. Returns 0 when it
// went, -1 when the connection is gone, -2 when it's too large for one frame.
//
//export DropletIphoneSend
func DropletIphoneSend(id C.int64_t, text C.int32_t, data *C.uint8_t, length C.int32_t) C.int32_t {
	c := conn(int64(id))
	if c == nil {
		return -1
	}
	b := C.GoBytes(unsafe.Pointer(data), length)
	if len(b) > 256*1024 {
		return -2
	}
	var err error
	if text != 0 {
		err = c.SendText(string(b))
	} else {
		err = c.SendBinary(b)
	}
	if err != nil {
		return -1
	}
	return 0
}

// DropletIphoneBuffered is how many bytes wait to go on a connection (-1: it's gone).
//
//export DropletIphoneBuffered
func DropletIphoneBuffered(id C.int64_t) C.int64_t {
	c := conn(int64(id))
	if c == nil {
		return -1
	}
	return C.int64_t(c.Buffered())
}

// DropletIphoneClose ends a connection; its closed event follows.
//
//export DropletIphoneClose
func DropletIphoneClose(id C.int64_t) {
	if c := conn(int64(id)); c != nil {
		c.Close()
	}
}

func main() {}
