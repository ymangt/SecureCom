package main

/*
#include "../FrameBridge.h"
*/
import "C"

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha512"
	"encoding/binary"
	"unsafe"
)

// Feed the *same* authenticated Opus bytes from the stock endpoint through
// Cisco SFrame in memory. This does not add SFrame support to the iOS binary.
type comparison struct {
	pair        *C.FramePair
	independent cipher.AEAD
	salt        []byte
	counter     uint64
	extra       int
}

func newComparison() *comparison {
	key := make([]byte, 32)
	rand.Read(key)
	ctx := C.frame_create(1, (*C.uint8_t)(unsafe.Pointer(&key[0])), 1)
	must(ctx != nil, "SFrame context")
	expand := func(label string, n int) []byte {
		suffix := binary.BigEndian.AppendUint64(nil, 1)
		suffix = binary.BigEndian.AppendUint16(suffix, 5)
		v, e := hkdf.Key(sha512.New, key, nil, "SFrame 1.0 Secret "+label+" "+string(suffix), n)
		must(e == nil, "SFrame key schedule")
		return v
	}
	block, e := aes.NewCipher(expand("key", 32))
	must(e == nil, "SFrame AES")
	gcm, e := cipher.NewGCM(block)
	must(e == nil, "SFrame GCM")
	return &comparison{pair: ctx, independent: gcm, salt: expand("salt", 12)}
}
func (c *comparison) close() { C.frame_free(c.pair) }
func (c *comparison) verify(pt []byte) {
	must(len(pt) > 0 && len(pt) <= 1275 && c.counter < 256, "comparison limits")
	dst := make([]byte, 1308)
	n := int(C.frame_seal(c.pair, (*C.uint8_t)(unsafe.Pointer(&pt[0])), C.int(len(pt)), 0, 0, (*C.uint8_t)(unsafe.Pointer(&dst[0])), 1308))
	header := []byte{0x10 | byte(c.counter)}
	if c.counter > 7 {
		header = []byte{0x18, byte(c.counter)}
	}
	must(n == len(pt)+len(header)+16 && bytes.Equal(dst[:len(header)], header), "SFrame profile")
	nonce := bytes.Clone(c.salt)
	binary.BigEndian.PutUint64(nonce[4:], binary.BigEndian.Uint64(nonce[4:])^c.counter)
	opened, e := c.independent.Open(nil, nonce, dst[len(header):n], header)
	must(e == nil && bytes.Equal(opened, pt), "SFrame recovery from native Opus")
	c.extra += n - len(pt)
	c.counter++
}
