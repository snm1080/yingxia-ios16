// Telegram's IGE mode uses Node's existing OpenSSL AES primitive on iOS.
// Keeping the cipher alive across blocks avoids the no-JIT JavaScript AES
// fallback without adding a native addon, executable code or WebAssembly.
const { createCipheriv, createDecipheriv, randomBytes } = require('node:crypto');
class IGE {
  constructor(key, iv) {
    if (!(key instanceof Uint8Array) || key.length !== 32) throw new Error('Key must be 32 bytes (AES-256)');
    if (!(iv instanceof Uint8Array) || iv.length !== 32) throw new Error('IV must be 32 bytes (2 * block size)');
    this.key = Buffer.from(key); this.iv = Buffer.from(iv); this.disposed = false;
  }
  encryptIge(plainText, output) {
    const padding = plainText.length % 16;
    const input = padding ? Buffer.concat([plainText, randomBytes(16 - padding)]) : plainText;
    return this.transform(input, output, false);
  }
  decryptIge(cipherText, output) {
    if (cipherText.length % 16) throw new Error('Cipher text must be multiple of 16 bytes');
    return this.transform(cipherText, output, true);
  }
  transform(data, output, decrypt) {
    if (this.disposed) throw new Error('IGE cipher is disposed');
    if (!(data instanceof Uint8Array)) throw new Error('IGE input must be binary data');
    if (output !== undefined && (!(output instanceof Uint8Array) || output.length < data.length)) throw new Error('IGE output buffer is too small');
    // Teleproto decrypts in-place. Snapshot ciphertext before writing so that
    // both exact aliases and overlapping views retain the preceding block.
    const input = Buffer.from(data);
    const result = output === undefined ? Buffer.alloc(input.length) : Buffer.from(output.buffer, output.byteOffset, input.length);
    const cipher = (decrypt ? createDecipheriv : createCipheriv)('aes-256-ecb', this.key, null);
    cipher.setAutoPadding(false);
    let previousCipher = this.iv.subarray(0, 16), previousPlain = this.iv.subarray(16, 32);
    const mixed = Buffer.alloc(16);
    try {
      for (let offset = 0; offset < input.length; offset += 16) {
        const block = input.subarray(offset, offset + 16);
        const before = decrypt ? previousPlain : previousCipher, after = decrypt ? previousCipher : previousPlain;
        for (let i = 0; i < 16; i++) mixed[i] = block[i] ^ before[i];
        const transformed = cipher.update(mixed);
        for (let i = 0; i < 16; i++) result[offset + i] = transformed[i] ^ after[i];
        previousCipher = decrypt ? block : result.subarray(offset, offset + 16);
        previousPlain = decrypt ? result.subarray(offset, offset + 16) : block;
      }
      cipher.final(); return result;
    } finally { mixed.fill(0); input.fill(0); }
  }
  static backend() { return 'node:crypto'; }
  dispose() { this.key.fill(0); this.iv.fill(0); this.disposed = true; }
}
module.exports = { IGE };
