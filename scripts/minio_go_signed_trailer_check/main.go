package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"runtime/debug"
	"strings"
	"sync"

	"github.com/minio/minio-go/v7"
	"github.com/minio/minio-go/v7/pkg/credentials"
)

const payloadMode = "STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER"

type wireRecord struct {
	Path          string `json:"path"`
	PayloadMode   string `json:"payload_mode"`
	Trailer       string `json:"trailer"`
	ContentLength int64  `json:"content_length"`
}

type roundTrip struct {
	Algorithm string `json:"algorithm"`
	Bytes     int64  `json:"bytes"`
	Passed    bool   `json:"passed"`
}

type summary struct {
	Status              string       `json:"status"`
	Bytes               int64        `json:"bytes"`
	MinioVersion        string       `json:"minio_version"`
	MinioModuleChecksum string       `json:"minio_module_checksum"`
	Wire                []wireRecord `json:"wire"`
	RoundTrips          []roundTrip  `json:"round_trips"`
}

type recordingTransport struct {
	base   http.RoundTripper
	mu     sync.Mutex
	wire   []wireRecord
	errors []string
}

func (t *recordingTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	if request.Method == http.MethodPut && strings.Contains(request.URL.Path, "/object-") {
		mode := request.Header.Get("x-amz-content-sha256")
		trailer := request.Header.Get("x-amz-trailer")
		if mode != payloadMode {
			t.mu.Lock()
			t.errors = append(t.errors, fmt.Sprintf("%s: unexpected mode %q", request.URL.Path, mode))
			t.mu.Unlock()
		}
		if trailer == "" {
			t.mu.Lock()
			t.errors = append(t.errors, fmt.Sprintf("%s: missing x-amz-trailer", request.URL.Path))
			t.mu.Unlock()
		}
		t.mu.Lock()
		t.wire = append(t.wire, wireRecord{
			Path:          request.URL.Path,
			PayloadMode:   mode,
			Trailer:       trailer,
			ContentLength: request.ContentLength,
		})
		t.mu.Unlock()
	}
	return t.base.RoundTrip(request)
}

func moduleIdentity() (string, string) {
	build, ok := debug.ReadBuildInfo()
	if !ok {
		return "", ""
	}
	for _, dependency := range build.Deps {
		if dependency.Path == "github.com/minio/minio-go/v7" {
			return dependency.Version, dependency.Sum
		}
	}
	return "", ""
}

func main() {
	if len(os.Args) != 4 {
		panic("usage: signed-trailer-check ENDPOINT ACCESS_KEY SECRET_KEY")
	}
	transport := &recordingTransport{base: http.DefaultTransport}
	client, err := minio.New(os.Args[1], &minio.Options{
		Creds:           credentials.NewStaticV4(os.Args[2], os.Args[3], ""),
		Secure:          false,
		Region:          "us-east-1",
		BucketLookup:    minio.BucketLookupPath,
		TrailingHeaders: true,
		Transport:       transport,
	})
	if err != nil {
		panic(err)
	}
	ctx := context.Background()
	bucket := "signed-trailer-bucket"
	if err := client.MakeBucket(ctx, bucket, minio.MakeBucketOptions{Region: "us-east-1"}); err != nil {
		panic(err)
	}
	body := bytes.Repeat([]byte("minio-go signed trailer payload\n"), 5000)
	checks := []struct {
		name    string
		kind    minio.ChecksumType
		trailer string
	}{
		{"crc32", minio.ChecksumCRC32, "x-amz-checksum-crc32"},
		{"sha256", minio.ChecksumSHA256, "x-amz-checksum-sha256"},
	}
	roundTrips := make([]roundTrip, 0, len(checks))
	for _, check := range checks {
		object := "object-" + check.name
		info, err := client.PutObject(ctx, bucket, object, bytes.NewReader(body), int64(len(body)), minio.PutObjectOptions{
			DisableMultipart: true,
			Checksum:         check.kind,
		})
		if err != nil {
			panic(fmt.Sprintf("put %s: %v", check.name, err))
		}
		if info.Size != int64(len(body)) {
			panic(fmt.Sprintf("put %s: size %d", check.name, info.Size))
		}
		reader, err := client.GetObject(ctx, bucket, object, minio.GetObjectOptions{})
		if err != nil {
			panic(fmt.Sprintf("get %s: %v", check.name, err))
		}
		got, readErr := io.ReadAll(reader)
		closeErr := reader.Close()
		if readErr != nil {
			panic(fmt.Sprintf("read %s: %v", check.name, readErr))
		}
		if closeErr != nil {
			panic(fmt.Sprintf("close %s: %v", check.name, closeErr))
		}
		if !bytes.Equal(got, body) {
			panic(fmt.Sprintf("round trip %s mismatch", check.name))
		}
		roundTrips = append(roundTrips, roundTrip{Algorithm: strings.ToUpper(check.name), Bytes: int64(len(got)), Passed: true})
	}
	if len(transport.errors) != 0 {
		panic(strings.Join(transport.errors, "; "))
	}
	if len(transport.wire) != len(checks) {
		panic(fmt.Sprintf("expected %d signed trailer requests, saw %d", len(checks), len(transport.wire)))
	}
	for index, record := range transport.wire {
		if record.Trailer != checks[index].trailer {
			panic(fmt.Sprintf("unexpected trailer %q for %s", record.Trailer, checks[index].name))
		}
	}
	version, checksum := moduleIdentity()
	result := summary{
		Status:              "passed",
		Bytes:               int64(len(body)),
		MinioVersion:        version,
		MinioModuleChecksum: checksum,
		Wire:                transport.wire,
		RoundTrips:          roundTrips,
	}
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(result); err != nil {
		panic(err)
	}
}
