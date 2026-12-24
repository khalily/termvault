package mem

import "runtime"

// ZeroBytes overwrites the contents of b with zeros to limit sensitive data lifetime in memory.
func ZeroBytes(b []byte) {
	if len(b) == 0 {
		return
	}
	clear(b)
	runtime.KeepAlive(b)
}

// ZeroByteSlices clears multiple byte slices in order.
func ZeroByteSlices(slices ...[]byte) {
	for _, s := range slices {
		ZeroBytes(s)
	}
}
