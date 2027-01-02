import { restClient } from '../_shared/supabase-rest.ts';
import { securityHeaders } from '../_shared/security-headers.ts';
import { publicBaseUrl } from '../_shared/public-url.ts';
import { advertisedCentralLogin } from '../_shared/https-address.ts';
import { AppCompatError, parseMinimumClientVersion, parseRelease } from '../_shared/release-info.ts';
import { EncryptionStatementError, publishedEncryption, serverKeyFor } from '../_shared/network-encryption.ts';

type InstanceManifest = {
  schemaVersion: number;
  instanceId: string;
  displayName: string;
  companyName: string;
  canonicalOrigin: string;
  capabilities: Record<string, boolean>;
  supportedApiVersions: string[];
};

async function readInstanceManifest(origin: string): Promise<InstanceManifest> {
  const value = Deno.env.get('INSTANCE_MANIFEST_JSON');
  if (!value) throw new Error('Instance manifest missing');
  const manifest = JSON.parse(value) as InstanceManifest;
  if (manifest.schemaVersion !== 1 ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(manifest.instanceId) ||
      !manifest.displayName?.trim() || !manifest.companyName?.trim() ||
      manifest.canonicalOrigin !== origin ||
      !Array.isArray(manifest.supportedApiVersions) || !manifest.supportedApiVersions.includes('1') ||
      !manifest.capabilities || typeof manifest.capabilities !== 'object' ||
      Object.values(manifest.capabilities).some(value => typeof value !== 'boolean')) {
    throw new Error('Invalid instance manifest');
  }
  // An instance.json written before the payments or the sync capability (WH-297) has no such key: it is off, the default of a new
  // installation. Reading a register page (WH-706) is offered only when the server also has its key: the router says so.
  manifest.capabilities = { payments: false, sync: false, ...manifest.capabilities, registerPhoto: Deno.env.get('REGISTER_PHOTO_READY') === 'true' };
  // Said below from what the server does, never from this file.
  delete manifest.capabilities.lanEncryption;
  return manifest;
}

// Six text values, each an empty string when missing, so the app never has to guess (WH-140).
function legalSettings(value: unknown): Record<string, string> {
  const given = (value && typeof value === 'object' ? value : {}) as Record<string, unknown>;
  const out: Record<string, string> = {};
  for (const key of ['legalName', 'city', 'state', 'grievanceName', 'grievanceEmail', 'grievancePhone']) {
    out[key] = typeof given[key] === 'string' ? (given[key] as string) : '';
  }
  return out;
}

Deno.serve(async (req: Request) => {
  if (req.method !== 'GET') return new Response('Method not allowed', { status: 405, headers: securityHeaders });
  try {
    const baseUrl = publicBaseUrl(Deno.env.get('SUPABASE_PUBLIC_URL'));
    const instance = await readInstanceManifest(baseUrl);
    // The minimum app build and the release come from files setup.sh writes (functions/_shared/release-info.ts), not from instance.json.
    const minimumClientVersion = parseMinimumClientVersion(Deno.env.get('APP_COMPAT_JSON'));
    const release = parseRelease(Deno.env.get('RELEASE_JSON'));
    const environment = Deno.env.get('APP_ENV') || 'development';
    // Central sign-in is offered only where functions/central-exchange could accept a token.
    // localCode: this facility also asks for its own SMS code at every sign-in (CENTRAL_LOCAL_CODE=on).
    const centralLogin = advertisedCentralLogin({
      authMode: Deno.env.get('AUTH_MODE'), appEnv: environment, issuer: Deno.env.get('CENTRAL_ISSUER'),
      jwksUrl: Deno.env.get('CENTRAL_JWKS_URL'), jwksFile: Deno.env.get('CENTRAL_JWKS_FILE'),
      localCode: Deno.env.get('CENTRAL_LOCAL_CODE'),
    });
    // Encrypted messages on the warehouse network (WH-701): said only while they work, with the key a phone seals its code sign-in to.
    const encryption = publishedEncryption(Deno.env.get('ENCRYPTION_JSON'));
    if (encryption && encryption.instanceId !== instance.instanceId) throw new EncryptionStatementError('network-encryption.json names another facility');
    const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
    if (!anonKey) throw new Error('Missing anon key');
    // The anon key only: get_public_config (migration 123) reads the two tables as its owner and returns just these fields.
    const client = restClient(Deno.env.get('SUPABASE_URL')!, anonKey);
    const { data: config, error } = await client.rpc('get_public_config', { p_environment: environment });
    if (error || !config) throw new Error('Configuration not seeded');
    return new Response(JSON.stringify({ success: true, data: {
      supabaseUrl: baseUrl, anonKey, environment, version: config.app_version,
      instanceId: instance.instanceId, displayName: instance.displayName,
      companyName: instance.companyName, canonicalOrigin: instance.canonicalOrigin,
      // Migration 172: payments follow the facility's "Record payments" setting in the database (Charging screen), not instance.json.
      capabilities: { ...instance.capabilities, payments: config.record_payments === true, ...(encryption ? { lanEncryption: true } : {}) },
      ...serverKeyFor(req, baseUrl, encryption), supportedApiVersions: instance.supportedApiVersions,
      minimumClientVersion, backendRelease: release.backendRelease, schemaHead: release.schemaHead,
      maintenanceMode: false, // fixed: apps before WH-28 reject a config without it; the "upgrading" 503 is the only signal
      centralLogin,
      urls: { publicConfig: `${baseUrl}/functions/v1/get-public-config`, fullConfig: `${baseUrl}/functions/v1/get-config` },
      featureFlags: config.feature_flags ?? {},
      // The facility's legal settings for the app's terms and privacy pages (migration 199); empty strings where not given.
      legal: legalSettings(config.legal),
    }, timestamp: new Date().toISOString() }), {
      headers: { ...securityHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
    });
  } catch (error) {
    console.error('Public configuration failed:', error instanceof Error ? error.message : 'unknown error');
    // Fails closed (a wrong minimum would mislead every phone), with the cause named: setup.sh writes the file on every run.
    const reason = error instanceof AppCompatError ? 'app-compat.json is missing or invalid in the state\'s public directory; run setup.sh again'
      : error instanceof EncryptionStatementError ? 'network-encryption.json is invalid in the state\'s public directory; run setup.sh again' : 'finish migrations and seed first';
    return new Response(JSON.stringify({ success: false, error: `Backend configuration unavailable; ${reason}` }), {
      status: 503, headers: { ...securityHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
    });
  }
});
