package totp

import (
	"crypto/hmac"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base32"
	"encoding/binary"
	"errors"
	"fmt"
	"hash"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/khalily/termvault/core/internal/mem"
)

type Algorithm string

const (
	AlgorithmSHA1   Algorithm = "SHA1"
	AlgorithmSHA256 Algorithm = "SHA256"
	AlgorithmSHA512 Algorithm = "SHA512"
)

type Config struct {
	Secret    []byte
	Algorithm Algorithm
	Digits    int
	Period    int
	Issuer    string
	Label     string
}

func (c *Config) Zero() {
	mem.ZeroBytes(c.Secret)
	c.Secret = nil
}

type Code struct {
	Value            string `json:"value"`
	RemainingSeconds int    `json:"remainingSeconds"`
	Period           int    `json:"period"`
}

func decodeBase32Secret(raw string) ([]byte, error) {
	cleaned := strings.ToUpper(strings.ReplaceAll(strings.ReplaceAll(strings.TrimSpace(raw), " ", ""), "-", ""))
	if cleaned == "" {
		return nil, errors.New("empty TOTP secret")
	}
	cleaned = strings.TrimRight(cleaned, "=")
	enc := base32.StdEncoding.WithPadding(base32.NoPadding)
	secret, err := enc.DecodeString(cleaned)
	if err != nil {
		return nil, fmt.Errorf("invalid base32 TOTP secret: %w", err)
	}
	if len(secret) == 0 {
		return nil, errors.New("decoded TOTP secret is empty")
	}
	return secret, nil
}

// ParseURI parses either a standard otpauth://totp/... URI (KeePassXC format) or a bare Base32 secret.
func ParseURI(raw string) (Config, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return Config{}, errors.New("empty TOTP specification")
	}

	if !strings.HasPrefix(strings.ToLower(trimmed), "otpauth://") {
		secret, err := decodeBase32Secret(trimmed)
		if err != nil {
			return Config{}, err
		}
		return Config{
			Secret:    secret,
			Algorithm: AlgorithmSHA1,
			Digits:    6,
			Period:    30,
		}, nil
	}

	u, err := url.Parse(trimmed)
	if err != nil {
		return Config{}, fmt.Errorf("invalid otpauth URI: %w", err)
	}
	if !strings.EqualFold(u.Host, "totp") {
		return Config{}, fmt.Errorf("unsupported otpauth type %q (only totp is supported)", u.Host)
	}

	q := u.Query()
	secretRaw := q.Get("secret")
	secret, err := decodeBase32Secret(secretRaw)
	if err != nil {
		return Config{}, err
	}

	alg := AlgorithmSHA1
	if a := strings.ToUpper(strings.TrimSpace(q.Get("algorithm"))); a != "" {
		switch Algorithm(a) {
		case AlgorithmSHA1, AlgorithmSHA256, AlgorithmSHA512:
			alg = Algorithm(a)
		default:
			mem.ZeroBytes(secret)
			return Config{}, fmt.Errorf("unsupported TOTP algorithm %q", a)
		}
	}

	digits := 6
	if d := strings.TrimSpace(q.Get("digits")); d != "" {
		n, err := strconv.Atoi(d)
		if err != nil || (n != 6 && n != 8) {
			mem.ZeroBytes(secret)
			return Config{}, fmt.Errorf("unsupported TOTP digits %q (expected 6 or 8)", d)
		}
		digits = n
	}

	period := 30
	if p := strings.TrimSpace(q.Get("period")); p != "" {
		n, err := strconv.Atoi(p)
		if err != nil || n <= 0 {
			mem.ZeroBytes(secret)
			return Config{}, fmt.Errorf("invalid TOTP period %q", p)
		}
		period = n
	}

	return Config{
		Secret:    secret,
		Algorithm: alg,
		Digits:    digits,
		Period:    period,
		Issuer:    q.Get("issuer"),
		Label:     strings.TrimPrefix(u.Path, "/"),
	}, nil
}

// NormalizeToURI turns either a bare Base32 secret or an otpauth URI into a canonical otpauth://totp URI.
func NormalizeToURI(raw string, label string) (string, error) {
	cfg, err := ParseURI(raw)
	if err != nil {
		return "", err
	}
	defer cfg.Zero()

	if strings.HasPrefix(strings.ToLower(strings.TrimSpace(raw)), "otpauth://") {
		return strings.TrimSpace(raw), nil
	}
	enc := base32.StdEncoding.WithPadding(base32.NoPadding)
	secretB32 := enc.EncodeToString(cfg.Secret)
	lbl := strings.TrimSpace(label)
	if lbl == "" {
		lbl = "TermVault"
	}
	q := url.Values{}
	q.Set("secret", secretB32)
	q.Set("algorithm", string(cfg.Algorithm))
	q.Set("digits", strconv.Itoa(cfg.Digits))
	q.Set("period", strconv.Itoa(cfg.Period))
	u := &url.URL{
		Scheme:   "otpauth",
		Host:     "totp",
		Path:     "/" + lbl,
		RawQuery: q.Encode(),
	}
	return u.String(), nil
}

// Generate computes the RFC 6238 TOTP code at timestamp now.
func Generate(cfg Config, now time.Time) (Code, error) {
	if len(cfg.Secret) == 0 {
		return Code{}, errors.New("empty TOTP secret")
	}
	period := cfg.Period
	if period <= 0 {
		period = 30
	}
	digits := cfg.Digits
	if digits == 0 {
		digits = 6
	}
	if digits != 6 && digits != 8 {
		return Code{}, fmt.Errorf("unsupported digits %d", digits)
	}

	var hashFn func() hash.Hash
	switch cfg.Algorithm {
	case "", AlgorithmSHA1:
		hashFn = sha1.New
	case AlgorithmSHA256:
		hashFn = sha256.New
	case AlgorithmSHA512:
		hashFn = sha512.New
	default:
		return Code{}, fmt.Errorf("unsupported algorithm %q", cfg.Algorithm)
	}

	unix := now.Unix()
	if unix < 0 {
		unix = 0
	}
	counter := uint64(unix) / uint64(period)
	remaining := period - int(uint64(unix)%uint64(period))

	var msg [8]byte
	binary.BigEndian.PutUint64(msg[:], counter)

	mac := hmac.New(hashFn, cfg.Secret)
	_, _ = mac.Write(msg[:])
	sum := mac.Sum(nil)
	defer mem.ZeroBytes(sum)

	offset := sum[len(sum)-1] & 0x0f
	codeInt := (uint32(sum[offset]&0x7f) << 24) |
		(uint32(sum[offset+1]) << 16) |
		(uint32(sum[offset+2]) << 8) |
		uint32(sum[offset+3])

	mod := uint32(1000000)
	if digits == 8 {
		mod = 100000000
	}
	val := codeInt % mod
	return Code{
		Value:            fmt.Sprintf("%0*d", digits, val),
		RemainingSeconds: remaining,
		Period:           period,
	}, nil
}
