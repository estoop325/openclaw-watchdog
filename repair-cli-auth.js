#!/usr/bin/env node
/**
 * repair-cli-auth.js
 *
 * Re-syncs CLI device token after gateway restart.
 * Authenticates using the gateway shared token (bypassing a broken device token),
 * then rotates the CLI device token and saves it to device-auth.json.
 *
 * Run after any gateway restart to restore CLI auth without needing `openclaw doctor`.
 *
 * Usage: node repair-cli-auth.js
 */

const path = require('path');
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const { execSync } = require('child_process');

// Resolve ws from the OpenClaw node_modules (works on both homebrew and npm installs)
function resolveWs() {
  const candidates = [
    '/opt/homebrew/lib/node_modules/openclaw/node_modules/ws',
    '/usr/local/lib/node_modules/openclaw/node_modules/ws',
    path.join(os.homedir(), '.npm-global/lib/node_modules/openclaw/node_modules/ws'),
  ];
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  // Fall back to global ws if available
  return 'ws';
}

const WebSocket = require(resolveWs());

const OPENCLAW_DIR = path.join(os.homedir(), '.openclaw');
const DEVICE_JSON = path.join(OPENCLAW_DIR, 'identity', 'device.json');
const DEVICE_AUTH_JSON = path.join(OPENCLAW_DIR, 'identity', 'device-auth.json');
const CONFIG_JSON = path.join(OPENCLAW_DIR, 'openclaw.json');
const GW_URL = 'ws://127.0.0.1:18789';
const ROLE = 'operator';
const SCOPES = ['operator.admin', 'operator.approvals', 'operator.pairing'];

function b64url(buf) {
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=/g, '');
}
function sign(pem, payload) {
  return b64url(crypto.sign(null, Buffer.from(payload, 'utf8'), crypto.createPrivateKey(pem)));
}
function pubRaw(pem) {
  const d = crypto.createPublicKey(pem).export({ type: 'spki', format: 'der' });
  return b64url(d.slice(-32));
}

async function repair() {
  const device = JSON.parse(fs.readFileSync(DEVICE_JSON, 'utf8'));
  const config = JSON.parse(fs.readFileSync(CONFIG_JSON, 'utf8'));
  const GW_TOKEN = config.gateway?.auth?.token;
  const CLI_ID = device.deviceId;

  if (!GW_TOKEN) throw new Error('No gateway.auth.token in config');

  console.log(`Connecting to ${GW_URL} with gateway token...`);

  return new Promise((resolve, reject) => {
    const ws = new WebSocket(GW_URL);

    ws.on('message', raw => {
      const msg = JSON.parse(raw.toString());

      if (msg.event === 'connect.challenge') {
        const nonce = msg.payload.nonce;
        const signedAtMs = Date.now();
        const payloadStr = ['v2', CLI_ID, 'cli', 'cli', ROLE, SCOPES.join(','), String(signedAtMs), GW_TOKEN, nonce].join('|');
        ws.send(JSON.stringify({
          type: 'req', id: 'c1', method: 'connect',
          params: {
            minProtocol: 3, maxProtocol: 3, role: ROLE, scopes: SCOPES,
            client: { id: 'cli', mode: 'cli', platform: os.platform(), version: '2026.2.21-2' },
            device: { id: CLI_ID, publicKey: pubRaw(device.publicKeyPem), signature: sign(device.privateKeyPem, payloadStr), signedAt: signedAtMs, nonce },
            auth: { token: GW_TOKEN }
          }
        }));
      } else if (msg.type === 'res' && msg.id === 'c1') {
        if (!msg.ok) { ws.close(); reject(new Error(`Connect failed: ${msg.error?.message}`)); return; }
        console.log('Authenticated. Rotating CLI device token...');
        ws.send(JSON.stringify({
          type: 'req', id: 'r1', method: 'device.token.rotate',
          params: { deviceId: CLI_ID, role: ROLE, scopes: SCOPES }
        }));
      } else if (msg.type === 'res' && msg.id === 'r1') {
        ws.close();
        const newToken = msg.payload?.token;
        if (!newToken) { reject(new Error(`Rotate failed: ${JSON.stringify(msg.error)}`)); return; }

        const store = {
          version: 1, deviceId: CLI_ID,
          tokens: { operator: { token: newToken, role: ROLE, scopes: SCOPES, updatedAtMs: Date.now() } }
        };
        fs.writeFileSync(DEVICE_AUTH_JSON, JSON.stringify(store, null, 2) + '\n', { mode: 0o600 });
        console.log(`New token saved: ${newToken.slice(0, 12)}...`);
        resolve(newToken);
      }
    });

    ws.on('error', e => reject(new Error(`WebSocket error: ${e.message}`)));
    ws.on('close', (code) => { if (code === 1008) reject(new Error(`Gateway rejected (1008)`)); });
    setTimeout(() => { ws.close(); reject(new Error('Timeout')); }, 10000);
  });
}

async function main() {
  console.log('Checking gateway...');
  for (let i = 0; i < 15; i++) {
    try {
      execSync('openclaw gateway status 2>&1 | grep -q running', { timeout: 3000 });
      break;
    } catch { await new Promise(r => setTimeout(r, 2000)); }
  }

  try {
    await repair();

    // Auto-approve any pending pairing requests
    try {
      const listOut = execSync('openclaw devices list 2>&1', { timeout: 8000 }).toString();
      const requestMatch = listOut.match(/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/g);
      if (requestMatch && requestMatch.length > 0) {
        for (const requestId of requestMatch) {
          try {
            execSync(`openclaw devices approve ${requestId} 2>&1`, { timeout: 8000 });
            console.log(`✅ Auto-approved pending pairing request: ${requestId}`);
          } catch { /* ignore individual failures */ }
        }
      }
    } catch { console.log('⚠️  Could not check/approve pending pairing requests'); }

    // Verify
    try {
      execSync('openclaw cron list >/dev/null 2>&1', { timeout: 8000 });
      console.log('✅ CLI auth working');
    } catch {
      console.log('⚠️  CLI still failing — may need openclaw doctor');
      process.exit(1);
    }
  } catch (e) {
    console.error('❌ Repair failed:', e.message);
    process.exit(1);
  }
}

main();
