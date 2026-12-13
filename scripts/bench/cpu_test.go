// Cost of selected operations on synthetic payloads, excluding network and storage.
package bench

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"strings"
	"testing"
)

func BenchmarkVerify(b *testing.B) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		b.Fatal(err)
	}
	msg := make([]byte, 512)
	sig := ed25519.Sign(priv, msg)
	for b.Loop() {
		if !ed25519.Verify(pub, msg, sig) {
			b.Fatal("bad signature")
		}
	}
}

type item struct {
	ID, Title, Body, URL string
	Price                int64
}

func BenchmarkJSON(b *testing.B) {
	for _, test := range []struct {
		name                   string
		rows, body, signatures int
	}{
		{"Hit", 20, 120, 20},
		{"Miss", 21, 400, 20},
		{"Card", 1, 2000, 4},
		{"Event", 1, 1800, 0},
	} {
		b.Run(test.name, func(b *testing.B) {
			rows := make([]item, test.rows)
			for i := range rows {
				rows[i] = item{strings.Repeat("0", 36), "Заголовок", strings.Repeat("x", test.body), "/media/123?expires=60", 100}
			}
			payload, err := json.Marshal(rows)
			if err != nil {
				b.Fatal(err)
			}
			key := make([]byte, 32)
			for b.Loop() {
				var decoded []item
				if err := json.Unmarshal(payload, &decoded); err != nil {
					b.Fatal(err)
				}
				for i := 0; i < test.signatures; i++ {
					mac := hmac.New(sha256.New, key)
					mac.Write([]byte(decoded[i%len(decoded)].URL))
					mac.Sum(nil)
				}
				if _, err := json.Marshal(decoded); err != nil {
					b.Fatal(err)
				}
			}
			b.ReportMetric(float64(len(payload)), "bytes/op")
		})
	}
}

func BenchmarkHashUpload(b *testing.B) {
	file := make([]byte, 2_000_000)
	for b.Loop() {
		sha256.Sum256(file)
	}
}
