package mem

import "testing"

func TestZeroBytesClearsBuffer(t *testing.T) {
	buf := []byte("super-secret-password-material")
	ZeroBytes(buf)
	for i, b := range buf {
		if b != 0 {
			t.Fatalf("expected byte %d to be 0, got %d", i, b)
		}
	}
}

func TestZeroBytesNilAndEmpty(t *testing.T) {
	ZeroBytes(nil)
	ZeroBytes([]byte{})
}

func TestZeroByteSlicesClearsAll(t *testing.T) {
	a := []byte("alpha")
	b := []byte("bravo")
	ZeroByteSlices(a, b, nil)
	for i, v := range a {
		if v != 0 {
			t.Fatalf("slice a byte %d not zeroed: %d", i, v)
		}
	}
	for i, v := range b {
		if v != 0 {
			t.Fatalf("slice b byte %d not zeroed: %d", i, v)
		}
	}
}
