// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

// The examples that AWS has of a signed request to S3, each with the signature
// it comes to there:
// https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html
func TestARequestIsSignedAsAWSHasIt(t *testing.T) {
	key := Key{"AKIAIOSFODNN7EXAMPLE", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"}
	at := time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC)
	for _, one := range []struct {
		method, path, query, digest string
		header                      map[string]string
		signature                   string
	}{
		{http.MethodGet, "/test.txt", "", nothing, map[string]string{"Range": "bytes=0-9"},
			"f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"},
		{http.MethodPut, "/test%24file.text", "", "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072",
			map[string]string{"Date": "Fri, 24 May 2013 00:00:00 GMT", "X-Amz-Storage-Class": "REDUCED_REDUNDANCY"},
			"98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"},
		{http.MethodGet, "/", "lifecycle=", nothing, nil,
			"fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"},
		{http.MethodGet, "/", "max-keys=2&prefix=J", nothing, nil,
			"34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"},
	} {
		path, err := url.PathUnescape(one.path)
		if err != nil {
			t.Fatal(err)
		}
		request := &http.Request{Method: one.method, Header: http.Header{}, URL: &url.URL{
			Scheme: "https", Host: "examplebucket.s3.amazonaws.com", Path: path, RawPath: one.path, RawQuery: one.query,
		}}
		for name, value := range one.header {
			request.Header.Set(name, value)
		}
		sign(request, key, "us-east-1", one.digest, at)
		if said := request.Header.Get("Authorization"); !strings.HasSuffix(said, ",Signature="+one.signature) {
			t.Errorf("%s %s?%s: %s", one.method, one.path, one.query, said)
		}
	}
}

func TestWhereAKeyIs(t *testing.T) {
	aws := &S3{Bucket: "homes", Region: "eu-west-1"}
	own := &S3{Bucket: "homes", Region: "eu-west-1", Endpoint: "https://s3.example:9000"}
	list := url.Values{"prefix": {"a b/"}, "list-type": {"2"}}
	for _, one := range []struct{ is, want string }{
		{aws.address("group/claim", nil), "https://homes.s3.eu-west-1.amazonaws.com/group/claim"},
		{own.address("group/claim", nil), "https://s3.example:9000/homes/group/claim"},
		{own.address("", list), "https://s3.example:9000/homes/?list-type=2&prefix=a%20b%2F"},
	} {
		if one.is != one.want {
			t.Errorf("%s, and not %s", one.is, one.want)
		}
	}
}
