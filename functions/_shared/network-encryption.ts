// What this server says about encrypted messages on the warehouse network (WH-701; docs/API_CONTRACT.md, "Encryption on the LAN path"). The router
// passes the text of public/network-encryption.json, which scripts/lan.sh writes once the LAN signer itself has said that it encrypts, and removes
// when the operator turns the encryption or the LAN path off. No file: the facility does not encrypt, and every answer is as it was before.
//
// A phone goes back to readable messages when an answer over https says nothing about the encryption. So a statement that is there and cannot be
// read is an error, never "no encryption".
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const HEX_KEY = /^[0-9a-f]{64}$/;

/** The facility's instance id, and the server's public key as 64 hexadecimal digits. */
export type EncryptionStatement = { instanceId: string; publicKey: string };
export class EncryptionStatementError extends Error {}

/** The statement in `text` (ENCRYPTION_JSON), or null when there is none. */
export function publishedEncryption(text: string | undefined): EncryptionStatement | null {
  if (text === undefined) return null;
  let value: Partial<EncryptionStatement> | null = null;
  try { value = JSON.parse(text); } catch { /* refused below */ }
  if (typeof value?.instanceId !== 'string' || !UUID.test(value.instanceId) || typeof value.publicKey !== 'string' || !HEX_KEY.test(value.publicKey)) {
    throw new EncryptionStatementError('network-encryption.json cannot be read');
  }
  return { instanceId: value.instanceId, publicKey: value.publicKey };
}

/** The server's public key as an answer may carry it: only one that leaves over https through the public gateway, like the session's own key
 * (lan-key.ts). A phone must never take the key from the Wi-Fi. */
export function serverKeyFor(req: Request, publicBaseUrl: string, encryption: EncryptionStatement | null): { lanServerKey?: string } {
  const overHttps = req.headers.get('x-warehouse-path') === 'public' && publicBaseUrl.startsWith('https://');
  return encryption && overHttps ? { lanServerKey: encryption.publicKey } : {};
}
