// Client for the live hook inside the PoB app (mcp/bridge/live.lua): same call() interface as PoB in pob.js.
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';

const PORT = Number(process.env.POB_LIVE_PORT) || 47913;
const TOKEN_FILE = path.join(import.meta.dirname, '..', '.live-token');
const CALL_TIMEOUT_MS = 120_000;

export class LivePoB {
  #sock = null;
  #token = null;
  #buf = '';
  #pending = new Map();
  #nextId = 1;
  #connecting = null;

  get connected() { return this.#sock !== null; }

  // Resolves true when connected, false when the app (with the hook) is not running.
  connect(timeoutMs = 1000) {
    if (this.#sock) return Promise.resolve(true);
    if (this.#connecting) return this.#connecting;
    let token;
    try {
      token = fs.readFileSync(TOKEN_FILE, 'utf8').trim();
    } catch {
      return Promise.resolve(false);
    }
    this.#connecting = new Promise((resolve) => {
      const sock = net.connect({ host: '127.0.0.1', port: PORT });
      sock.setEncoding('utf8');
      const done = (ok) => {
        clearTimeout(timer);
        this.#connecting = null;
        resolve(ok);
      };
      const timer = setTimeout(() => { sock.destroy(); done(false); }, timeoutMs);
      sock.once('connect', () => {
        this.#sock = sock;
        this.#token = token;
        this.#buf = '';
        done(true);
      });
      sock.on('data', (d) => this.#onData(d));
      sock.on('error', () => done(false));
      sock.on('close', () => {
        if (this.#sock === sock) this.#sock = null;
        const err = new Error('connection to the PoB app was closed');
        for (const p of this.#pending.values()) p.reject(err);
        this.#pending.clear();
        done(false);
      });
    });
    return this.#connecting;
  }

  #onData(chunk) {
    this.#buf += chunk;
    let nl;
    while ((nl = this.#buf.indexOf('\n')) >= 0) {
      const line = this.#buf.slice(0, nl);
      this.#buf = this.#buf.slice(nl + 1);
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      const p = this.#pending.get(msg.id);
      if (p) {
        this.#pending.delete(msg.id);
        p.resolve(msg.response);
      } else if (msg.response && !msg.response.ok) {
        // e.g. "bad token" after PoB restarted: drop the connection, the next call reconnects
        this.#sock?.destroy();
      }
    }
  }

  async call(cmd, params = {}) {
    if (!(await this.connect())) throw new Error('PoB app is not reachable');
    const id = this.#nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#pending.delete(id);
        reject(new Error(`PoB app did not answer within ${CALL_TIMEOUT_MS / 1000}s (a popup or a minimised window can pause it)`));
      }, CALL_TIMEOUT_MS);
      this.#pending.set(id, {
        resolve: (r) => { clearTimeout(timer); resolve(r); },
        reject: (e) => { clearTimeout(timer); reject(e); },
      });
      this.#sock.write(JSON.stringify({ token: this.#token, id, cmd, params }) + '\n');
    });
  }

  stop() { this.#sock?.destroy(); }
}
