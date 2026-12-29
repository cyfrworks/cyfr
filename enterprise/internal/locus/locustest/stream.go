// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package locustest

import (
	"bytes"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
)

// Welcomes fails unless the Locus that a home was told of welcomes that home:
// it is at its address by a key the home's identities have, and knows the home
// by its secret. It is the first exchange of contracts/vectors/locus_stream.json
// and no more, by an opening that comes before any of the home's own.
func Welcomes(id string, told control.Locus) error {
	text, err := os.ReadFile(told.Identities)
	if err != nil {
		return err
	}
	var known struct {
		Loci map[string]struct {
			Key string `json:"tls_key"`
		}
	}
	if err := json.Unmarshal(text, &known); err != nil {
		return err
	}
	connection, err := tls.DialWithDialer(&net.Dialer{Timeout: time.Second}, "tcp", told.Address, &tls.Config{
		MinVersion: tls.VersionTLS13, NextProtos: []string{"cyfr-locus/5"},
		// It has no name and nobody vouches for it: the key is who it is.
		InsecureSkipVerify: true,
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			leaf, err := x509.ParseCertificate(raw[0])
			if err != nil {
				return err
			}
			key, _ := leaf.PublicKey.(ed25519.PublicKey)
			for _, one := range known.Loci {
				if held, err := base64.RawURLEncoding.DecodeString(one.Key); err == nil && len(held) > 0 && bytes.Equal(held, key) {
					return nil
				}
			}
			return errors.New("it is by a key that the home's identities have not")
		},
	})
	if err != nil {
		return err
	}
	defer connection.Close()
	if err := connection.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		return err
	}
	state := connection.ConnectionState()
	exported, err := state.ExportKeyingMaterial("EXPORTER-cyfr-locus/5", nil, 32)
	if err != nil {
		return err
	}
	root, err := hex.DecodeString(string(told.Secret))
	if err != nil {
		return err
	}
	const activation, generation = "00000000-0000-7000-8000-000000000000", 1
	worker := mac(root, "cyfr-locus/v1/runtime\n"+told.Service)
	hello, err := json.Marshal(map[string]any{"hello": map[string]any{
		"v": 5, "home": id, "activation": activation, "generation": generation,
		"mac": base64.RawURLEncoding.EncodeToString(mac(worker, fmt.Sprintf("cyfr-locus/v1/runtime/hello\n%s\n%s\n%d\n%x", id, activation, generation, exported))),
	}})
	if err != nil {
		return err
	}
	frame := binary.BigEndian.AppendUint32(nil, uint32(5+len(hello)))
	if _, err := connection.Write(append(append(frame, 'c', 0, 0, 0, 0), hello...)); err != nil {
		return err
	}
	head := make([]byte, 9)
	if _, err := io.ReadFull(connection, head); err != nil {
		return err
	}
	answered := make([]byte, min(binary.BigEndian.Uint32(head), 64<<10)-5)
	if _, err := io.ReadFull(connection, answered); err != nil {
		return err
	}
	var says struct{ Welcome *struct{ Service string } }
	if err := json.Unmarshal(answered, &says); err != nil || says.Welcome == nil || says.Welcome.Service != told.Service {
		return fmt.Errorf("it answered %s", answered)
	}
	return nil
}

func mac(key []byte, of string) []byte {
	by := hmac.New(sha256.New, key)
	_, _ = by.Write([]byte(of))
	return by.Sum(nil)
}
