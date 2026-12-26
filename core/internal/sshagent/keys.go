package sshagent

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"fmt"
	"strings"

	"golang.org/x/crypto/ssh"

	"github.com/khalily/termvault/core/internal/mem"
)

type GeneratedKeyPair struct {
	PrivateKeyPEM []byte
	PublicKey     string
	Fingerprint   string
	Algorithm     string
}

func ParsePrivateKey(pemBytes []byte, passphrase []byte) (ssh.Signer, ssh.PublicKey, error) {
	if len(pemBytes) == 0 {
		return nil, nil, errors.New("empty private key")
	}
	var signer ssh.Signer
	var err error
	if len(passphrase) > 0 {
		signer, err = ssh.ParsePrivateKeyWithPassphrase(pemBytes, passphrase)
		if err != nil {
			// Fall back to unencrypted parse ONLY if error indicates key is not encrypted.
			var missing *ssh.PassphraseMissingError
			if errors.As(err, &missing) {
				return nil, nil, err
			}
			// OpenSSH returns "x509: decryption password incorrect" or similar on wrong passphrase;
			// retry without passphrase only if the block has no encryption header.
			block, _ := pem.Decode(pemBytes)
			if block != nil && !x509.IsEncryptedPEMBlock(block) && !strings.Contains(strings.ToLower(err.Error()), "passphrase") && !strings.Contains(strings.ToLower(err.Error()), "decrypt") && !strings.Contains(strings.ToLower(err.Error()), "cipher") {
				signer, err = ssh.ParsePrivateKey(pemBytes)
			}
		}
	} else {
		signer, err = ssh.ParsePrivateKey(pemBytes)
	}
	if err != nil {
		return nil, nil, fmt.Errorf("parse private key: %w", err)
	}
	return signer, signer.PublicKey(), nil
}

func GenerateKeyPair(kind, comment, passphrase string) (GeneratedKeyPair, error) {
	var rawPriv any
	var alg string
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "", "ed25519":
		_, priv, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return GeneratedKeyPair{}, fmt.Errorf("generate ed25519 key: %w", err)
		}
		rawPriv = priv
		alg = "ssh-ed25519"
	case "rsa-2048":
		priv, err := rsa.GenerateKey(rand.Reader, 2048)
		if err != nil {
			return GeneratedKeyPair{}, fmt.Errorf("generate rsa-2048 key: %w", err)
		}
		rawPriv = priv
		alg = "ssh-rsa"
	case "rsa-4096", "rsa":
		priv, err := rsa.GenerateKey(rand.Reader, 4096)
		if err != nil {
			return GeneratedKeyPair{}, fmt.Errorf("generate rsa-4096 key: %w", err)
		}
		rawPriv = priv
		alg = "ssh-rsa"
	default:
		return GeneratedKeyPair{}, fmt.Errorf("unsupported SSH key type %q (expected ed25519, rsa-2048, or rsa-4096)", kind)
	}

	var block *pem.Block
	var err error
	if passphrase != "" {
		pass := []byte(passphrase)
		defer mem.ZeroBytes(pass)
		block, err = ssh.MarshalPrivateKeyWithPassphrase(rawPriv, comment, pass)
	} else {
		block, err = ssh.MarshalPrivateKey(rawPriv, comment)
	}
	if err != nil {
		return GeneratedKeyPair{}, fmt.Errorf("marshal openssh private key: %w", err)
	}
	privPEM := pem.EncodeToMemory(block)

	signer, err := ssh.NewSignerFromKey(rawPriv)
	if err != nil {
		mem.ZeroBytes(privPEM)
		return GeneratedKeyPair{}, fmt.Errorf("build signer from generated key: %w", err)
	}
	pub := signer.PublicKey()
	authorized := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))
	if strings.TrimSpace(comment) != "" {
		authorized += " " + strings.TrimSpace(comment)
	}
	return GeneratedKeyPair{
		PrivateKeyPEM: privPEM,
		PublicKey:     authorized,
		Fingerprint:   ssh.FingerprintSHA256(pub),
		Algorithm:     alg,
	}, nil
}
