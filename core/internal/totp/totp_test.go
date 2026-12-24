package totp

import (
	"testing"
	"time"
)

func TestParseURIOtpAuthAndBareSecret(t *testing.T) {
	cfg, err := ParseURI("otpauth://totp/Jump:alice?secret=JBSWY3DPEHPK3PXP&issuer=Jump&algorithm=SHA256&digits=8&period=60")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.Algorithm != AlgorithmSHA256 {
		t.Fatalf("expected SHA256, got %v", cfg.Algorithm)
	}
	if cfg.Digits != 8 {
		t.Fatalf("expected 8 digits, got %d", cfg.Digits)
	}
	if cfg.Period != 60 {
		t.Fatalf("expected 60s period, got %d", cfg.Period)
	}

	bare, err := ParseURI("jbsw y3dp ehpk 3pxp")
	if err != nil {
		t.Fatalf("unexpected error for bare secret: %v", err)
	}
	if bare.Algorithm != AlgorithmSHA1 || bare.Digits != 6 || bare.Period != 30 {
		t.Fatalf("unexpected defaults for bare secret: %+v", bare)
	}
}

func TestParseURIInvalidInputs(t *testing.T) {
	cases := []string{
		"",
		"   ",
		"otpauth://hotp/Test?secret=JBSWY3DPEHPK3PXP",
		"otpauth://totp/Test",
		"otpauth://totp/Test?secret=!!!invalid!!!",
		"otpauth://totp/Test?secret=JBSWY3DPEHPK3PXP&algorithm=MD5",
		"otpauth://totp/Test?secret=JBSWY3DPEHPK3PXP&digits=7",
		"otpauth://totp/Test?secret=JBSWY3DPEHPK3PXP&period=0",
	}
	for _, raw := range cases {
		if _, err := ParseURI(raw); err == nil {
			t.Fatalf("expected error for %q, got nil", raw)
		}
	}
}

// RFC 6238 Appendix B test vectors (8-digit TOTP).
func TestGenerateRFC6238Vectors(t *testing.T) {
	// ASCII "12345678901234567890" -> Base32 GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ
	const sha1Secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
	// SHA256 seed: 32 bytes "12345678901234567890123456789012"
	const sha256Secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA"
	// SHA512 seed: 64 bytes "1234567890..."
	const sha512Secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA"

	tests := []struct {
		name      string
		uri       string
		timestamp int64
		want      string
		wantRem   int
	}{
		{"SHA1-59", "otpauth://totp/test?secret=" + sha1Secret + "&algorithm=SHA1&digits=8&period=30", 59, "94287082", 1},
		{"SHA1-1111111109", "otpauth://totp/test?secret=" + sha1Secret + "&algorithm=SHA1&digits=8&period=30", 1111111109, "07081804", 1},
		{"SHA1-1234567890", "otpauth://totp/test?secret=" + sha1Secret + "&algorithm=SHA1&digits=8&period=30", 1234567890, "89005924", 30},
		{"SHA1-2000000000", "otpauth://totp/test?secret=" + sha1Secret + "&algorithm=SHA1&digits=8&period=30", 2000000000, "69279037", 10},
		{"SHA256-59", "otpauth://totp/test?secret=" + sha256Secret + "&algorithm=SHA256&digits=8&period=30", 59, "46119246", 1},
		{"SHA256-1234567890", "otpauth://totp/test?secret=" + sha256Secret + "&algorithm=SHA256&digits=8&period=30", 1234567890, "91819424", 30},
		{"SHA512-59", "otpauth://totp/test?secret=" + sha512Secret + "&algorithm=SHA512&digits=8&period=30", 59, "90693936", 1},
		{"SHA512-1234567890", "otpauth://totp/test?secret=" + sha512Secret + "&algorithm=SHA512&digits=8&period=30", 1234567890, "93441116", 30},
		{"SHA1-6digit-59", "otpauth://totp/test?secret=" + sha1Secret + "&algorithm=SHA1&digits=6&period=30", 59, "287082", 1},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := ParseURI(tc.uri)
			if err != nil {
				t.Fatalf("ParseURI failed: %v", err)
			}
			got, err := Generate(cfg, time.Unix(tc.timestamp, 0))
			if err != nil {
				t.Fatalf("Generate failed: %v", err)
			}
			if got.Value != tc.want {
				t.Fatalf("value mismatch: want %s, got %s", tc.want, got.Value)
			}
			if got.RemainingSeconds != tc.wantRem {
				t.Fatalf("remaining mismatch: want %d, got %d", tc.wantRem, got.RemainingSeconds)
			}
		})
	}
}

func TestFormatCanonicalURI(t *testing.T) {
	uri, err := NormalizeToURI("jbsw y3dp ehpk 3pxp", "jump")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	cfg, err := ParseURI(uri)
	if err != nil {
		t.Fatalf("normalized URI failed to parse: %v (%s)", err, uri)
	}
	if cfg.Digits != 6 || cfg.Period != 30 || cfg.Algorithm != AlgorithmSHA1 {
		t.Fatalf("unexpected parsed config: %+v", cfg)
	}
}
