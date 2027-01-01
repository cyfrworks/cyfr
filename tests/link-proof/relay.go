// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"tailscale.com/derp/derpserver"
	"tailscale.com/net/stunserver"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// relayPort is the one port the stand-in serves HTTPS on: the port of
// tailcat.DefaultDERPMapURL (https://tailcat.dev/derpmap.json) and of
// its map's relay. stunPort is the relay's STUN.
const (
	relayPort = 443
	stunPort  = 3478
)

// relay is tailcat.dev as the link service meets it, from outside the
// product, and the relay its map names. Over HTTPS on relayPort, under a
// certificate for both of its names signed by an authority it makes at
// start, it serves /derpmap.json, a relay map of one region whose one
// node is the second name, and tailscale.com's DERP server at /derp;
// STUN on stunPort. Once DIR/next exists the map also holds the region
// --next names, whose one node is the first name, and the first region is
// no longer measured: a start that chooses its region then takes the
// second, whose node the link's address names in place of the first's,
// and one that keeps the first still finds it. While DIR/away exists it
// serves no map, and the relay goes on. The authority's
// certificate is written to DIR/ca.pem, which the link service and the
// proof's client trust through SSL_CERT_FILE; its key never leaves this
// process. It prints "serving" once both listen, and one line for each
// map it serves: "map <method> <host> Tailcat-Mode=<header>", with " next"
// after it for the second map, and "away" for each it does not.
func relay(args []string) error {
	fs := flag.NewFlagSet("relay", flag.ContinueOnError)
	out := fs.String("out", "", "the folder the authority's certificate goes to")
	names := fs.String("names", "", "the map's host and the relay's, comma separated")
	region := fs.Int("region", 0, "the relay region's number")
	next := fs.Int("next", 0, "the region the map adds once DIR/next exists")
	if err := fs.Parse(args); err != nil {
		return err
	}
	hosts := strings.Split(*names, ",")
	if *out == "" || len(hosts) != 2 || hosts[0] == "" || hosts[1] == "" || *region < 1 || *next < 1 || *next == *region {
		return errors.New("usage: link-proof relay --out DIR --names MAP,RELAY --region N --next M")
	}
	cert, caPEM, err := authority(hosts)
	if err != nil {
		return err
	}
	one := relayMap(map[int]string{*region: hosts[1]})
	two := relayMap(map[int]string{*region: hosts[1], *next: hosts[0]})
	two.Regions[tailcfg.DERPRegionID(*region)].NoMeasureNoHome = true
	bodies := [2][]byte{}
	for i, m := range []*tailcfg.DERPMap{one, two} {
		if bodies[i], err = json.Marshal(m); err != nil {
			return err
		}
	}

	stun := stunserver.New(context.Background())
	if err := stun.Listen(":" + strconv.Itoa(stunPort)); err != nil {
		return err
	}
	go stun.Serve()

	d := derpserver.New(key.NewNode(), logger.Discard)
	mux := http.NewServeMux()
	mux.Handle("/derp", derpserver.Handler(d))
	mux.HandleFunc("/derp/probe", derpserver.ProbeHandler)
	mux.HandleFunc("/derp/latency-check", derpserver.ProbeHandler)
	mux.HandleFunc("/derpmap.json", func(w http.ResponseWriter, r *http.Request) {
		if _, err := os.Stat(filepath.Join(*out, "away")); err == nil {
			fmt.Println("away")
			http.Error(w, "away", http.StatusServiceUnavailable)
			return
		}
		served, suffix := bodies[0], ""
		if _, err := os.Stat(filepath.Join(*out, "next")); err == nil {
			served, suffix = bodies[1], " next"
		}
		fmt.Printf("map %s %s Tailcat-Mode=%q%s\n", r.Method, r.Host, r.Header.Get("Tailcat-Mode"), suffix)
		w.Header().Set("Content-Type", "application/json")
		w.Write(served)
	})
	// HTTP/1.1 alone, as the relay's upgrade needs: the listener offers
	// no h2.
	ln, err := tls.Listen("tcp", ":"+strconv.Itoa(relayPort), &tls.Config{Certificates: []tls.Certificate{cert}})
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(*out, "ca.pem"), caPEM, 0o644); err != nil {
		return err
	}
	fmt.Println("serving")
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second, ErrorLog: log.New(io.Discard, "", 0)}
	return srv.Serve(ln)
}

// relayMap is a relay map of the regions hosts names, each one node on
// its host, which both sides find by its name on the link network, having
// no address of its own.
func relayMap(hosts map[int]string) *tailcfg.DERPMap {
	m := &tailcfg.DERPMap{Regions: map[tailcfg.DERPRegionID]*tailcfg.DERPRegion{}}
	for n, host := range hosts {
		id := tailcfg.DERPRegionID(n)
		m.Regions[id] = &tailcfg.DERPRegion{
			RegionID:   id,
			RegionCode: "link-proof-" + strconv.Itoa(n),
			RegionName: "The link proof's relay",
			Nodes: []*tailcfg.DERPNode{{
				Name: strconv.Itoa(n), RegionID: id, HostName: host,
				IPv6: "none", STUNPort: stunPort, DERPPort: relayPort,
			}},
		}
	}
	return m
}

// authority makes a certificate authority and, signed by it, the
// stand-in's certificate for hosts: the certificate and its key, and the
// authority's certificate in PEM.
func authority(hosts []string) (tls.Certificate, []byte, error) {
	now := time.Now()
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	ca := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "The link proof's authority"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, &caKey.PublicKey, caKey)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	ca, err = x509.ParseCertificate(caDER)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: hosts[0]},
		DNSNames:     hosts,
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, ca, &leafKey.PublicKey, caKey)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	cert := tls.Certificate{Certificate: [][]byte{leafDER, caDER}, PrivateKey: leafKey}
	return cert, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), nil
}
