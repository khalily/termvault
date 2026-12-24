package sshagent

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/pem"
	"strings"
	"testing"
)

func TestGenerateAndParseEd25519AndRSA(t *testing.T) {
	edPair, err := GenerateKeyPair("ed25519", "test-ed", "pass123")
	if err != nil {
		t.Fatalf("GenerateKeyPair ed25519 failed: %v", err)
	}
	if !strings.HasPrefix(edPair.PublicKey, "ssh-ed25519 ") {
		t.Fatalf("unexpected ed25519 public key: %q", edPair.PublicKey)
	}
	if !strings.HasPrefix(edPair.Fingerprint, "SHA256:") {
		t.Fatalf("unexpected fingerprint: %q", edPair.Fingerprint)
	}

	signer, pub, err := ParsePrivateKey(edPair.PrivateKeyPEM, []byte("pass123"))
	if err != nil {
		t.Fatalf("ParsePrivateKey ed25519 failed: %v", err)
	}
	if signer == nil || pub == nil {
		t.Fatalf("expected non-nil signer and pub")
	}
	if _, _, err := ParsePrivateKey(edPair.PrivateKeyPEM, []byte("wrong")); err == nil {
		t.Fatalf("expected error with wrong passphrase")
	}

	// Legacy PKCS#1 RSA PEM (common format for cloud-provider .pem keys)
	rawRSA, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("generate rsa key: %v", err)
	}
	rsaPEM := pem.EncodeToMemory(&pem.Block{
		Type:  "RSA PRIVATE KEY",
		Bytes: x509.MarshalPKCS1PrivateKey(rawRSA),
	})
	rsaSigner, rsaPub, err := ParsePrivateKey(rsaPEM, nil)
	if err != nil {
		t.Fatalf("ParsePrivateKey PKCS#1 RSA failed: %v", err)
	}
	if rsaSigner == nil || rsaPub.Type() != "ssh-rsa" {
		t.Fatalf("unexpected rsa pub type: %v", rsaPub)
	}
}
